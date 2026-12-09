import Foundation
import LocalJournalCore
#if UI_TEST_SUPPORT
#if !SWIFT_PACKAGE
@_spi(LocalJournalUITestFixture) import LocalJournalUITestFixtureSupport
#endif
#endif
import Observation
import SwiftUI
import Darwin
import CryptoKit

#if LOCALJOURNAL_TIMELINE_MEDIA_INDEX_TEST_SUPPORT
@_cdecl("LocalJournalTimelineMediaIndexTestSupportV1")
public func localJournalTimelineMediaIndexTestSupportV1() -> Int32 {
    1
}
#endif

#if LOCALJOURNAL_AUTOSAVE_TEST_SUPPORT
@_cdecl("LocalJournalAutosaveTestSupportV1")
public func localJournalAutosaveTestSupportV1() -> Int32 {
    1
}
#endif

#if LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
@_cdecl("LocalJournalPhotoKitDisableTestSupportV1")
public func localJournalPhotoKitDisableTestSupportV1() -> Int32 {
    1
}
#endif

#if os(iOS)
import UIKit
#endif

enum LegacyJournalMigrationState: Equatable {
    case notRequired
    case required
}

private extension Error {
    var isStoreTimeout: Bool {
        guard let error = self as? JournalAppIOError else {
            return false
        }
        if case .timedOut = error {
            return true
        }
        return false
    }

    var userSafeDescription: String {
        if let error = self as? JournalAppIOError, let description = error.errorDescription {
            return description
        }

        let nsError = self as NSError
        if nsError.domain == NSCocoaErrorDomain || nsError.domain == NSPOSIXErrorDomain {
            let fileLabel: String?
            if let path = nsError.userInfo[NSFilePathErrorKey] as? String {
                fileLabel = URL(fileURLWithPath: path).lastPathComponent
            } else if let url = nsError.userInfo[NSURLErrorKey] as? URL {
                fileLabel = url.lastPathComponent
            } else {
                fileLabel = nil
            }
            if let fileLabel, !fileLabel.isEmpty {
                return "File access failed for \(fileLabel) (\(nsError.domain) \(nsError.code))"
            }
            return "File access failed (\(nsError.domain) \(nsError.code))"
        }

        if let localized = (self as? LocalizedError)?.errorDescription, !localized.isEmpty {
            return localized
        }
        return "\(nsError.domain) \(nsError.code)"
    }
}

struct EntryMonthSection: Identifiable {
    var id: String
    var title: String
    var entries: [JournalEntry]

    var summary: String {
        let mediaCount = entries.reduce(0) { $0 + $1.sidecar.mediaRefs.count }
        var parts = ["\(entries.count) entries"]
        if mediaCount > 0 {
            parts.append("\(mediaCount) media")
        }
        return parts.joined(separator: " • ")
    }
}

struct MediaAvailabilitySummary: Equatable {
    var total: Int
    var localOriginals: Int
    var downloading: Int
    var waiting: Int
    var lowRes: Int
    var unavailable: Int

    init(refs: [MediaRef]) {
        total = refs.count
        localOriginals = refs.filter { $0.resolvedAvailabilityStatus == .localOriginal }.count
        downloading = refs.filter { $0.resolvedAvailabilityStatus == .downloading }.count
        waiting = refs.filter { $0.resolvedAvailabilityStatus == .iCloud }.count
        lowRes = refs.filter { $0.resolvedAvailabilityStatus == .lowRes }.count
        unavailable = refs.filter { $0.resolvedAvailabilityStatus == .unavailable }.count
    }

    var compactLine: String {
        guard total > 0 else { return "0 media" }
        var parts = ["\(total) media"]
        if localOriginals > 0 { parts.append("\(localOriginals) local originals") }
        if downloading > 0 { parts.append("\(downloading) downloading") }
        if waiting > 0 { parts.append("\(waiting) waiting") }
        if lowRes > 0 { parts.append("\(lowRes) low-res") }
        if unavailable > 0 { parts.append("\(unavailable) unavailable") }
        return parts.joined(separator: " • ")
    }
}

struct EntryLocationSection: Identifiable {
    var id: String
    var title: String
    var entries: [JournalEntry]

    var summary: String {
        "\(entries.count) entries"
    }
}

struct EntryCoordinate: Hashable {
    var latitude: Double
    var longitude: Double

    var label: String {
        String(format: "%.4f, %.4f", latitude, longitude)
    }
}

struct EntryMapPoint: Identifiable, Equatable {
    var id: String
    var title: String
    var coordinate: EntryCoordinate
    var entries: [JournalEntry]

    var latestDate: Date {
        entries.first?.date ?? .distantPast
    }

    var entryCount: Int {
        entries.count
    }

    var mediaCount: Int {
        entries.reduce(0) { $0 + $1.sidecar.mediaRefs.count }
    }

    var summary: String {
        var parts = ["\(entryCount) entries"]
        if mediaCount > 0 {
            parts.append("\(mediaCount) media")
        }
        return parts.joined(separator: " • ")
    }
}

struct EntryTagSummary: Identifiable {
    var tag: String
    var count: Int

    var id: String { tag }

    var displayTitle: String {
        "#\(tag)"
    }
}

struct LocationNameSummary: Identifiable, Equatable {
    var clusterKey: String
    var name: String
    var fallbackLabel: String
    var entryCount: Int
    var mediaCount: Int

    var id: String { clusterKey }

    var displayTitle: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackLabel : trimmed
    }

    var detail: String {
        var parts = ["\(entryCount) entries"]
        if mediaCount > 0 {
            parts.append("\(mediaCount) media")
        }
        return parts.joined(separator: " • ")
    }
}

private typealias EntryCollections = JournalEntryCollections

private struct ValidatedJournalRoot: Sendable {
    var url: URL
    var store: JournalStore
    var defaultsIntent: JournalRootDefaultsIntent
    var allowsMissingManagedRoot: Bool
    var requiresSecurityScope: Bool
    var bookmarkData: Data?
}

private struct PreparedJournalRoot: Sendable {
    var validated: ValidatedJournalRoot
    var repositoryRootID: JournalRootID
    var repository: any JournalRepository
    var state: VersionedJournalState
    var writerAvailability: JournalRepositoryWriterAvailability
    var productionAccessController: JournalProductionAccessController?
    var productionBackupProvider: JournalVerifiedProductionBackupProvider?
    var productionAccessSnapshot: JournalProductionAccessSnapshot?
    var authoritativeBranchSnapshot: JournalEntryBranchSnapshot?
    var verifiedCreationDates: [EntryID: Date]
    var conflictInboxSnapshot: JournalConflictInboxSnapshot?
    var bookmarkData: Data?
    var draftRecoveryStore: JournalDraftRecoveryStore?
    var draftRecoveryRecords: [JournalDraftRecoveryRecord]
    var draftRecoveryHealth: DraftRecoveryHealth
}

private enum ManagedICloudRootRebindOutcome: Equatable {
    case unchanged
    case rebound
    case failed
}

enum AuthoritativeBranchResolutionStrategy: Equatable, Sendable {
    case mergeAllText
    case keepHead(eventHash: String)
}

enum DraftRecoveryHealth: Equatable, Sendable {
    case unavailable
    case ready(recordCount: Int)
    case failed(message: String)
    case requiresRestart(message: String)
}

private enum JournalRepositoryWriterAvailability: Equatable, Sendable {
    case writable
    case writerActivationRequired
    case identityUnavailable(String)

    var unavailableReason: String? {
        switch self {
        case .writable:
            return nil
        case .writerActivationRequired:
            return "Writing is disabled until this journal is activated for revision-safe writes."
        case .identityUnavailable(let reason):
            return "Writing is disabled because the app identity is unavailable. \(reason)"
        }
    }
}

private struct ActiveRepositoryContext: Sendable {
    var rootSession: JournalRootSessionIdentity
    var repositorySessionID: JournalRepositorySessionID
    var repository: any JournalRepository
    var mutations: JournalRepositoryMutationService
}

private struct EntryMutationTarget: Sendable {
    var logicalID: EntryID
    var base: VersionedEntry
    var dateString: String
    var rootSession: JournalRootSessionIdentity
    var repositorySessionID: JournalRepositorySessionID
}

struct MountedEntryLifecycleTarget: Sendable {
    var logicalID: EntryID?
    var storageID: String
    var rootID: JournalRootID?
    var rootSessionGeneration: UInt64
}

enum DayMediaScanState: Equatable, Sendable {
    /// Nothing to report: media is painted, or the day has no photos.
    case idle
    /// Photos is being checked for this day's media.
    case scanning
    /// Photos did not answer in time or returned an error.
    case failed
    /// Photos access is missing, so this day's media cannot be shown.
    case needsPhotosAccess(PhotoPermissionState)
}

struct MountedMediaEntryContext: Sendable {
    var entry: JournalEntry
    var dayMedia: [MediaRef]
    var target: MountedEntryLifecycleTarget
}

/// The presentation item captures both the media and its originating entry in
/// the same synchronous tap. The cover/sheet must never reconstruct that
/// context later from a selection that may already have changed.
struct MountedMediaPreviewPresentation: Identifiable, Sendable {
    let id: UUID
    var ref: MediaRef
    var entryContext: MountedMediaEntryContext

    init(
        ref: MediaRef,
        entryContext: MountedMediaEntryContext,
        id: UUID = UUID()
    ) {
        self.id = id
        self.ref = ref
        self.entryContext = entryContext
    }
}

struct JournalPendingEntrySave: Equatable, Sendable {
    var operationID: UUID
    var logicalID: EntryID?
}

enum JournalEntrySaveOutcome: Sendable {
    case saved(VersionedEntry)
    case conflict(VersionedEntry)
    case pending(JournalPendingEntrySave)
    /// The repository result remains authoritative, but the recovery lease
    /// could not be released with a proven binding. The editor must retain its
    /// draft and require a reload instead of treating this as a retryable save.
    case recoveryRequired(VersionedEntry?)
    case failed

    var didSave: Bool {
        if case .saved = self { return true }
        return false
    }
}

enum JournalConflictCopySaveOutcome: Sendable {
    case saved(URL)
    case pending(JournalPendingEntrySave)
    case recoveryRequired(URL?)
    case failed
}

private enum JournalDraftRepositoryMutationKind: Sendable {
    case canonicalEntry
    case conflictCopy
}

private struct JournalRepositoryMutationExecution: Sendable {
    var resolution: JournalRepositoryMutationResolution
    var draftRecoveryRelease: JournalDraftRecoveryLeaseRelease?
}

private enum BootstrapJournalRootNormalization: Sendable {
    case legacyOrStaleRoot
    case staleBookmark(Data)
    case unsafeProtectedConfiguration
}

private enum JournalRootAccessError: LocalizedError, Sendable {
    case unavailable
    case notDirectory
    case symbolicLink
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "The journal folder is unavailable."
        case .notDirectory:
            return "The selected journal location is not a folder."
        case .symbolicLink:
            return "Daypost cannot use a symbolic link as its journal folder."
        case .permissionDenied:
            return "Daypost no longer has permission to read the journal folder."
        }
    }

    var closeReason: JournalRootCloseReason {
        switch self {
        case .permissionDenied:
            return .permissionLost
        case .unavailable, .notDirectory, .symbolicLink:
            return .rootDisconnected
        }
    }
}

private final class JournalRootLoadErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var messageStorage: String?
    private var closeReasonStorage: JournalRootCloseReason?

    func record(_ error: Error) {
        let accessError = error as? JournalRootAccessError
        let nsError = error as NSError
        let closeReason: JournalRootCloseReason?
        if let accessError {
            closeReason = accessError.closeReason
        } else if nsError.domain == NSPOSIXErrorDomain,
                  nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
            closeReason = .permissionLost
        } else if nsError.domain == NSCocoaErrorDomain,
                  nsError.code == NSFileReadNoPermissionError {
            closeReason = .permissionLost
        } else {
            closeReason = nil
        }
        lock.withLock {
            messageStorage = error.userSafeDescription
            closeReasonStorage = closeReason
        }
    }

    var message: String? {
        lock.withLock { messageStorage }
    }

    var closeReason: JournalRootCloseReason? {
        lock.withLock { closeReasonStorage }
    }
}

/// Carries the entry file stamps a snapshot load took before reading, from
/// its detached load task back to the commit.
private final class JournalEntryTreeStampsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: JournalEntryTreeStamps?

    func record(_ stamps: JournalEntryTreeStamps?) {
        lock.withLock { storage = stamps }
    }

    var stamps: JournalEntryTreeStamps? {
        lock.withLock { storage }
    }
}

/// A one-shot continuation gate whose cancellation path never captures the
/// main-actor app model. UI-test barrier state stays isolated while Swift 6
/// cancellation remains data-race safe.
private final class UITestCancellationBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Never>?
    private var isReleased = false

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let shouldResume = lock.withLock {
                    if isReleased {
                        return true
                    }
                    self.continuation = continuation
                    return false
                }
                if shouldResume {
                    continuation.resume()
                }
            }
        } onCancel: {
            self.release()
        }
    }

    func release() {
        let continuation = lock.withLock {
            guard !isReleased else { return nil as CheckedContinuation<Void, Never>? }
            isReleased = true
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume()
    }
}

/// Balances one successful `startAccessingSecurityScopedResource()` call. The
/// coordinator owns this object and is the only component that releases it.
private final class AppJournalRootLease: JournalRootLease, @unchecked Sendable {
    private let url: URL
    private let didStartAccessing: Bool
    private let lock = NSLock()
    private var isReleased = false

    init(url: URL, requiresSecurityScope: Bool) throws {
        self.url = url
        if requiresSecurityScope {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            guard didStartAccessing else {
                throw JournalRootAccessError.permissionDenied
            }
            self.didStartAccessing = true
        } else {
            // App-owned and isolated UI-test roots do not carry a security-
            // scoped bookmark. Asking Security.framework for a lease anyway
            // adds a blocking startup call and can make a plain local root
            // appear scoped when it is not.
            self.didStartAccessing = false
        }
    }

    init(nonScopedURL url: URL) {
        self.url = url
        self.didStartAccessing = false
    }

    func release() {
        let shouldStop = lock.withLock { () -> Bool in
            guard !isReleased else { return false }
            isReleased = true
            return didStartAccessing
        }
        if shouldStop {
            url.stopAccessingSecurityScopedResource()
        }
    }

    deinit {
        release()
    }
}



private enum JournalAppIOError: LocalizedError {
    case timedOut(String)
    case protectedOfficialJournalRoot
    case mutationAdmissionClosed
    case journalReadOnly(String)

    var errorDescription: String? {
        switch self {
        case .timedOut(let label):
            return "\(label) timed out"
        case .protectedOfficialJournalRoot:
            return "LocalJournal Local cannot use the official LocalJournal journal folder."
        case .mutationAdmissionClosed:
            return "A journal folder transition is in progress."
        case .journalReadOnly(let reason):
            return reason
        }
    }
}

extension JournalEntry {
    var locationSummary: String? {
        locatedMediaRefs.first?.locationLabel
    }

    var primaryCoordinate: EntryCoordinate? {
        guard let ref = locatedMediaRefs.first, let latitude = ref.latitude, let longitude = ref.longitude else {
            return nil
        }
        return EntryCoordinate(latitude: latitude, longitude: longitude)
    }

    var locationClusterKey: String? {
        locatedMediaRefs.first?.locationClusterKey
    }

    var locatedMediaRefs: [MediaRef] {
        visibleMediaRefs.filter(\.hasLocation)
    }

    func applyingAvailability(_ result: MediaAvailabilityResult, to ref: MediaRef) -> JournalEntry {
        var entry = self
        entry.sidecar.mediaRefs = entry.sidecar.mediaRefs.map { current in
            current.representsSameMedia(as: ref) ? current.withAvailability(result) : current
        }
        entry.sidecar.pinnedMedia = entry.sidecar.pinnedMedia.map { current in
            current.representsSameMedia(as: ref) ? current.withAvailability(result) : current
        }
        entry.sidecar.hiddenMedia = entry.sidecar.hiddenMedia.map { current in
            current.representsSameMedia(as: ref) ? current.withAvailability(result) : current
        }
        return entry
    }
}

private struct TimelineMediaIndexJob: Sendable {
    var target: EntryMutationTarget
    var date: Date
    var injectedRefsForUITesting: [MediaRef]? = nil

    var entryID: String { target.base.locator.storageBasename }
}

private enum UITestConflictCopyPendingTerminal: String {
    case succeeded
    case rejected
    case recoveryRequired
}

private struct FilteredEntryProjectionKey: Equatable {
    var entriesGeneration: UInt64
    var firstInstallDraftsGeneration: UInt64
    var draftRecoveryGeneration: UInt64
    var searchText: String
    var searchResultGeneration: UInt64
    var browseMode: String
    var listFilter: String
    var selectedTag: String?
    var showsMemories: Bool
    var anchorDay: String
    var journalScope: String
    var journalLibraryGeneration: UInt64
}

private struct LocationProjectionKey: Equatable {
    var filtered: FilteredEntryProjectionKey
    var locationNamesGeneration: UInt64
    var isEnabled: Bool
}

@MainActor
@Observable
final class JournalAppModel: @unchecked Sendable {
    var entries: [JournalEntry] = [] {
        didSet {
            if entriesProjectionGeneration < UInt64.max {
                entriesProjectionGeneration += 1
            }
        }
    }
    var trashEntries: [JournalEntry] = []
    /// Entries being moved to Trash right now. Their rows are hidden at once
    /// and come back if the move fails; the move itself takes seconds on a
    /// phone (history load, write, upload).
    private(set) var optimisticallyTrashedStorageIDs: Set<String> = [] {
        didSet {
            if entriesProjectionGeneration < UInt64.max {
                entriesProjectionGeneration += 1
            }
        }
    }
    private let featureStateStore: JournalFeatureStateStore
    var editorFeatureState: JournalEditorFeatureState { featureStateStore.editor }
    var entriesFeatureState: JournalEntriesFeatureState { featureStateStore.entries }
    var mediaFeatureState: JournalMediaFeatureState { featureStateStore.media }
    var memoriesFeatureState: JournalMemoriesFeatureState { featureStateStore.memories }
    var settingsFeatureState: JournalSettingsFeatureState { featureStateStore.settings }
    private(set) var searchResultGeneration: UInt64 = 0
    var isLocationSurfacesEnabled: Bool {
        didSet {
            preferences.setLocationSurfacesEnabled(isLocationSurfacesEnabled)
            if !isLocationSurfacesEnabled, journalBrowseMode == .map {
                journalBrowseMode = .timeline
            }
        }
    }
    var customTemplates: [JournalTemplate] = []
    var locationNames: [JournalLocationName] = [] {
        didSet {
            if locationNamesGeneration < UInt64.max {
                locationNamesGeneration += 1
            }
        }
    }
    var statusMessage = "Ready"
    /// A short, visible outcome for something the user just did. iPhone has no
    /// persistent status footer, so `statusMessage` on its own is invisible
    /// there. Cleared automatically after a couple of seconds.
    private(set) var userNotice: String?
    @ObservationIgnored private var userNoticeTask: Task<Void, Never>?

    /// Why the last swipe-to-Trash could not start; the list shows it as a toast.
    private(set) var trashFailureNotice: String?

    func postUserNotice(_ text: String, seconds: Double = 3) {
        userNotice = text
        AccessibilityNotification.Announcement(text).post()
        userNoticeTask?.cancel()
        userNoticeTask = Task { [weak self] in
            try? await self?.scheduler.sleep(
                nanoseconds: UInt64(seconds * 1_000_000_000)
            )
            guard !Task.isCancelled else { return }
            self?.userNotice = nil
        }
    }
    private(set) var externalBackupStatusMessage: String?
    private(set) var journalMutationState: JournalMutationState?
    private(set) var repositoryMutationCompletionGeneration: UInt64 = 0
    private(set) var journalRootSessionGeneration: UInt64 = 0
    private(set) var journalRepositoryRootID: JournalRootID?
    private(set) var draftRecoveryRecords: [JournalDraftRecoveryRecord] = []
    private var supersededDraftRecoveryBlocks: [
        UUID: (rootID: JournalRootID, latestGeneration: UInt64)
    ] = [:]
    private(set) var draftRecoveryChangeGeneration: UInt64 = 0
    private(set) var draftRecoveryHealth: DraftRecoveryHealth = .unavailable
    private(set) var firstInstallDrafts: [JournalFirstInstallDraftRecord] = [] {
        didSet {
            if firstInstallDraftsProjectionGeneration < UInt64.max {
                firstInstallDraftsProjectionGeneration += 1
            }
            scheduleFirstInstallDraftCloudReconciliation()
            scheduleJournalSafetyClockWake()
        }
    }
    private(set) var firstInstallDraftsProjectionGeneration: UInt64 = 0
    private(set) var selectedFirstInstallDraftID: EntryID?
    private(set) var firstInstallDraftCloudProtectionGenerationByEntryID: [
        EntryID: UInt64
    ] = [:]
    private(set) var isUITestDraftRecoveryBarrierWaiting = false
    private(set) var isUITestMetadataAdmissionBarrierWaiting = false
    #if UI_TEST_SUPPORT
    private(set) var isUITestPendingTerminalBarrierWaiting = false
    private(set) var isUITestOrphanedTimelineInventoryWaiting = false
    private var uiTestOrphanedTimelineInventoryTask: Task<Void, Never>?
    private var uiTestOrphanedTimelineInventorySession: JournalRootSessionIdentity?
    private var uiTestOrphanedTimelineInventoryRepositoryRootID: JournalRootID?

    private func resetUITestOrphanedTimelineInventoryState() {
        uiTestOrphanedTimelineInventoryTask?.cancel()
        uiTestOrphanedTimelineInventoryTask = nil
        uiTestOrphanedTimelineInventorySession = nil
        uiTestOrphanedTimelineInventoryRepositoryRootID = nil
        isUITestOrphanedTimelineInventoryWaiting = false
    }
    #endif
    private(set) var didUITestMetadataAdmissionRejectDirtyDraft = false
    private(set) var uiTestSaveEntryCallCount = 0
    private(set) var uiTestSaveConflictCopyCallCount = 0
    var isLoadingEntries = false
    var isWaitingForInitialICloudEntries = false
    /// What the editor's same-day media area should say while it has no media
    /// to paint yet (issue #3). Scoped to one entry so a stale scan for a
    /// previous selection never paints into the current editor.
    private(set) var dayMediaScanState: DayMediaScanState = .idle
    private(set) var dayMediaScanEntryID: String?
    #if UI_TEST_SUPPORT
    private var didConsumeUITestDayMediaFailure = false
    #endif
    /// Latest iCloud upload facts for the journal folder (issue #4).
    private(set) var journalICloudUploadScan: JournalICloudUploadScan?
    private(set) var journalLastConfirmedProtectedAt: Date?
    private(set) var isRetryingJournalSafety = false
    private var journalSafetyMonitorTask: Task<Void, Never>?
    /// An iCloud account with iCloud Drive is on (the ubiquity token exists).
    private(set) var hasICloudAccount = true
    private(set) var isNetworkOffline = false
    private var journalNetworkPathMonitor: JournalNetworkPathMonitor?
    private var ubiquityIdentityObserver: NSObjectProtocol?
    /// When the current connecting / pending-upload spell began, so the
    /// safety answer can escalate once either lasts far too long.
    private var journalSafetyConnectingSince: Date?
    private var journalSafetyUploadPendingSince: Date?
    /// Hysteresis for the writer (issue #4): a refresh or promotion swaps the
    /// writer for a moment, and writing preparation runs in passes; neither
    /// alone may flash "Not backed up".
    private var journalWriterSafetyHold = JournalWriterSafetyHold()
    /// Local commits the latest upload scan has not seen yet.
    private var journalLastLocalWriteAt: Date?
    private var journalEntriesWrittenSinceScan: [String: Date] = [:]
    /// Bumped when a hold or stall limit passes so time-based answers are
    /// re-evaluated.
    private(set) var journalSafetyClockGeneration: UInt64 = 0
    private var journalSafetyClockTask: Task<Void, Never>?
    private var journalSafetyRescanTask: Task<Void, Never>?
    private var lastPersistedStreamedStartupState: VersionedJournalState?
    /// Journals and entry membership (issue #8).
    private(set) var journalLibrary: JournalLibrary = .empty {
        didSet {
            if journalLibraryGeneration < UInt64.max {
                journalLibraryGeneration += 1
            }
        }
    }
    private(set) var journalLibraryGeneration: UInt64 = 0
    private var journalLibraryModifiedAt: Date?
    /// The journal the list and every browse surface show. Per device.
    var journalScope: JournalScope = .all {
        didSet {
            preferences.setJournalScope(journalScope)
        }
    }
    var entryLoadError: String?
    private(set) var lastICloudRootTransitionError: String?
    private(set) var legacyJournalMigrationState: LegacyJournalMigrationState = .notRequired
    private(set) var productionAccessSnapshot: JournalProductionAccessSnapshot?
    private(set) var productionMutationServiceDiagnostic = "not attempted"
    private(set) var isUpdatingProductionAccess = false {
        didSet {
            if oldValue != isUpdatingProductionAccess {
                noteJournalWriterRefreshChanged()
            }
        }
    }
    private(set) var authoritativeBranchSnapshot: JournalEntryBranchSnapshot?
    /// Autosave can hit a held entry every few seconds; one inspection per
    /// window is enough to keep its hold current.
    private var lastEntryHoldRefreshAt: Date?
    private var verifiedCreationDatesByEntryID: [EntryID: Date] = [:]
    @ObservationIgnored private let creationDateCache = JournalCreationDateCache()
    @ObservationIgnored private let branchRefresh = JournalCoalescedRefresh()
    private(set) var entryCreationMetadataGeneration: UInt64 = 0
    private(set) var resolvingAuthoritativeBranchEntryID: EntryID?
    private(set) var conflictInboxSnapshot: JournalConflictInboxSnapshot?
    private(set) var isRefreshingConflictInbox = false
    private(set) var importingConflictOccurrenceToken: JournalConflictOccurrenceToken?
    private(set) var store: JournalStore
    let mediaLibrary: PhotoKitMediaLibrary
    private let preferences: AppJournalPreferences
    private let clock: any JournalRepositoryClock
    private let scheduler: any JournalScheduler
    private let mediaHydrationCoordinator: MediaHydrationCoordinator
    private let searchCache: SearchCache?
    private let startupSnapshotCache = JournalStartupSnapshotCache(
        url: JournalStartupSnapshotCache.defaultURL()
    )
    private var timelineCatalogPublisher: JournalTimelineCatalogPublisher?
    private let firstInstallDraftStore = JournalFirstInstallDraftStore(
        url: JournalAppModel.firstInstallDraftStoreURL()
    )
    private let externalIndex = ExternalMediaIndex()
    private let rootCoordinator: JournalRootCoordinator
    private let mutationAdmissionGate: JournalSessionMutationGate
    private let bootstrapRootScopeUnavailable: Bool
    private let bootstrapRootNormalization: BootstrapJournalRootNormalization?
    private let bootstrapBookmarkData: Data?
    private let appInstallIdentity: JournalAppInstallIdentity?
    private let appInstallIdentityError: JournalAppInstallIdentityError?
    private var repositorySession: JournalRepositorySession?
    private var repositorySessionGeneration: UInt64 = 0
    private var productionAccessController: JournalProductionAccessController?
    private var productionBackupProvider: JournalVerifiedProductionBackupProvider?
    private var externalBackupRootURL: URL?
    private var externalBackupRootLease: AppJournalRootLease?
    private var draftRecoveryStore: JournalDraftRecoveryStore?
    private var versionedState = VersionedJournalState()
    private var repositoryWriterAvailability: JournalRepositoryWriterAvailability = .writerActivationRequired {
        didSet {
            writerTrace("availability \(oldValue) -> \(repositoryWriterAvailability)")
            noteJournalWriterAvailabilityChange(from: oldValue)
            guard repositoryWriterAvailability == .writable,
                  oldValue != .writable else { return }
            scheduleWritingResumedPromotions()
        }
    }
    private var pendingRepositoryReconciliationTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingRepositoryReconciliationSuppressedTerminalIDs: Set<UUID> = []
    private var pendingRepositoryReconciliationDeferredTerminalIDs: Set<UUID> = []
    private var mediaRefreshTask: Task<Void, Never>?
    private var mediaHydrationTask: Task<Void, Never>?
    private var photoLibraryChangeObservationTask: Task<Void, Never>?
    private var photoLibraryChangeDebounceTask: Task<Void, Never>?
    private var lastObservedPhotoLibraryChangeSequence: UInt64 = 0
    private var timelineMediaIndexTask: Task<Void, Never>?
    private var initialICloudEntryLoadTask: Task<Void, Never>?
    private var iCloudContainerResolutionTask: Task<Void, Never>?
    private var iCloudContainerAttachRetryTask: Task<Void, Never>?
    private var iCloudContainerAttachRetryAttempt = 0
    /// Why the last automatic writing setup failed; the blocker alone (for
    /// example "still preparing a recovery snapshot") cannot say what to fix.
    private var lastProductionSetupFailure: String?
    private var iCloudContainerResolutionGeneration: UInt64 = 0
    private var productionWritingPreparationTask: Task<Void, Never>?
    private var productionWritingRetryTask: Task<Void, Never>?
    /// Step in the automatic setup retry backoff. Any pass not started by the
    /// retry itself, and any pass that ends writable, starts it over.
    private var productionWritingRetryAttempt = 0
    private var productionWritingPreparationGeneration: UInt64 = 0
    private var productionWritingPreparationPassID: UUID?
    private var isWriterRefreshAfterRejectionScheduled = false
    private var productionWritingWatchdogAt: Date?
    /// The writer this process installed and the registry generation it was
    /// built for; kept while later inspections stay writable at it.
    private var liveProductionWriter: (
        controller: ObjectIdentifier,
        sessionID: JournalRepositorySessionID,
        registryGeneration: JournalWriterRegistrySnapshotGeneration
    )?
    private var firstInstallDraftPromotionTask: Task<Void, Never>?
    /// Set when promotion is requested while a pass runs, so the pass runs
    /// once more instead of dropping the trigger.
    private var firstInstallDraftPromotionNeedsRerun = false
    private var firstInstallDraftPromotionRetryTask: Task<Void, Never>?
    private var firstInstallDraftPromotionRetryAttempt = 0
    private var firstInstallDraftCloudReconciliationTask: Task<Void, Never>?
    /// Set when a draft change or a deferred publish arrives while a
    /// reconciliation run is in flight, so the change is not left unpublished
    /// until some later trigger.
    private var firstInstallDraftCloudReconciliationNeedsRerun = false
    /// The recovery backup captures the whole root and fails with
    /// `sourceChanged` when this device replaces a recovery copy meanwhile;
    /// publishing waits for the capture to finish.
    private var isCapturingProductionBackup = false
    private var firstInstallDraftCloudPublishDeferred = false
    private var isApplyingFirstInstallDraftCloudReconciliation = false
    /// What this install's iCloud publisher held after its last successful
    /// write. Those generations become protected only once iCloud reports
    /// the file uploaded.
    private var lastPublishedFirstInstallDraftGenerations: [EntryID: UInt64] = [:]
    private var lastFirstInstallDraftSaveError: JournalFirstInstallDraftError?
    private var firstInstallDraftSaveFlightCounts: [EntryID: Int] = [:]
    /// Debounced promotion of the draft open in the editor; see
    /// `scheduleMountedFirstInstallDraftPromotion`.
    private var mountedFirstInstallDraftPromotionTask: Task<Void, Never>?
    private var mountedFirstInstallDraftPromotionEntryID: EntryID?
    private var mountedFirstInstallDraftPromotionToken = UUID()
    private var isMountedFirstInstallDraftPromotionCommitting = false
    private var draftRecoveryCheckpointPromotionTask: Task<Void, Never>?
    /// One background attempt per checkpoint generation and base per writer
    /// session, so a failing save can never loop with mutation completions.
    private var attemptedDraftRecoveryCheckpointPromotions: Set<String> = []
    private var didLoadFirstInstallDrafts = false
    private var isImportingMissingEntryRecovery = false
    /// The streamed entry index reported both active and trashed IDs for the
    /// current root, so an ID absent from it (and from the catalog) is
    /// really missing rather than not downloaded yet.
    private var didReceiveCompleteICloudInventory = false
    private var searchQueryTask: Task<Void, Never>?
    private var searchResultEntryIDs: Set<String>?
    private var searchResultQuery = ""
    private var searchResultRootID: JournalRootID?
    private var searchCacheRootID: JournalRootID?
    private var searchQueryGeneration: UInt64 = 0
    private var entriesProjectionGeneration: UInt64 = 0
    private var locationNamesGeneration: UInt64 = 0
    private var filteredEntriesCache: (
        key: FilteredEntryProjectionKey,
        value: [JournalEntry]
    )?
    private var availableTagsCache: (
        generation: UInt64,
        value: [EntryTagSummary]
    )?
    private(set) var isShowingCachedStartupSnapshot = false
    private(set) var isShowingLegacyStartupProjection = false
    /// The Apple Account the in-memory journal was loaded under: the account
    /// a cached startup projection was verified for, then the account signed
    /// in when the iCloud root attached. nil when unknown or not iCloud.
    /// State must never be kept, published or cached under another account.
    private var journalStateICloudIdentityFingerprint: String?
    #if os(macOS)
    /// Entry file stamps taken just before the snapshot this Mac last
    /// applied, kept current for its own saves. A difference means another
    /// device changed the journal.
    private var macAppliedEntryTreeStamps: JournalEntryTreeStamps?
    private var macExternalChangeCheckTask: Task<Void, Never>?
    #endif
    private(set) var iCloudTextHydrationCompleted = 0
    private(set) var iCloudTextHydrationTotal = 0
    /// Listed pairs the receive stream gave up on after bounded retries:
    /// present but unreadable, or confirmed absent from this root. They no
    /// longer count as loading, so one stuck pair cannot pin the journal in
    /// "Syncing" for the whole session.
    private(set) var iCloudTextHydrationUnreadable = 0
    private(set) var iCloudTextHydrationMissing = 0
    private var iCloudMissingStorageIDs: Set<String> = []
    /// Rows kept from the startup cache that this session has not yet read
    /// back from iCloud or saved itself. They stay non-editable and are never
    /// re-published, so an entry deleted elsewhere cannot come back from
    /// this device's cache.
    private var unverifiedRetainedStartupStorageIDs: Set<String> = []
    /// Bumped when a re-read from iCloud replaced the selected entry, so a
    /// clean editor can show the newer text.
    private(set) var selectedEntryExternalRefreshGeneration: UInt64 = 0
    /// Orders this device's own saves against iCloud re-reads already on
    /// their way, so an older re-read never replaces a newer save.
    private var localRepositoryCommitSequence: UInt64 = 0
    private var localCommitSequenceByStorageID: [String: UInt64] = [:]
    private var timelineCatalogEntriesByStorageID: [String: JournalTimelineCatalogEntry] = [:]
    private var hasLoadedTimelineCatalog = false
    private var timelineInventoryEntriesByStorageID: [String: JournalEntry] = [:]
    private var timelineCatalogPendingStorageIDs: Set<String> = []
    private var iCloudVerifiedStorageIDs: Set<String> = []
    private var isInitialJournalSafetyScanScheduled = false
    private var iCloudActiveInventoryStorageIDs: Set<String> = []
    private var iCloudTrashInventoryStorageIDs: Set<String> = []
    private var iCloudEntryHydrationCoordinator: ICloudEntryHydrationCoordinator?
    private var isICloudWatchingSuspended = false
    /// Diagnostics only: events that arrived for a root or journal that is no
    /// longer mounted. A steadily rising count means the stream is fenced off.
    private var droppedICloudEntryHydrationEventCount: UInt64 = 0
    private var isEditorInteractionActive = false
    private var entrySectionsCache: (
        key: FilteredEntryProjectionKey,
        value: [EntryMonthSection]
    )?
    private var locationSectionsCache: (
        key: LocationProjectionKey,
        value: [EntryLocationSection]
    )?
    private var mapPointsCache: (
        key: LocationProjectionKey,
        value: [EntryMapPoint]
    )?
    private var timelineMediaIndexQueue: [TimelineMediaIndexJob] = []
    private var queuedTimelineMediaIndexIDs: Set<String> = []
    private var automaticMediaRefreshMarks: [String: Date] = [:]
    private var automaticTimelineMediaIndexMarks: [String: Date] = [:]
    private var selectionAnchorEntryID: String?
    private var selectionGeneration = 0
    private var visibleJournalMutationID: UUID?
    private var journalMutationStatesByID: [UUID: JournalMutationState] = [:]
    private var journalMutationConflictsByID: [UUID: VersionedEntry] = [:]
    private var entryLoadPresentationGeneration: UInt64 = 0
    private var rootTransitionPresentationGeneration: UInt64 = 0
    private var didStart = false
    private var didInjectUITestSaveDelay = false
    private var didInjectUITestPendingRejectedSave = false
    private var didInjectUITestPendingRecoveryRequiredSave = false
    private var didInjectUITestConflictBeforeSave = false
    private var didInjectUITestPendingConflictCopy = false
    private var didInjectUITestCreatePendingAfterCommit = false
    private var didInjectUITestPendingSaveSuperseded = false
    private var didEnterUITestDraftRecoveryReturnBarrier = false
    private var didEnterUITestMetadataAdmissionBarrier = false
    private var uiTestDraftRecoveryBarrierContinuation: CheckedContinuation<Void, Never>?
    private let uiTestMetadataAdmissionBarrier = UITestCancellationBarrier()
    #if UI_TEST_SUPPORT
    private let uiTestPendingTerminalBarrier = UITestCancellationBarrier()
    #endif

    var authoritativeBranchConflicts: [JournalEntryBranchConflict] {
        authoritativeBranchSnapshot?.conflicts ?? []
    }

    var selectedDate: Date {
        get { editorFeatureState.selectedDate }
        set { updateEditorFeatureState { $0.selectedDate = newValue } }
    }

    var selectedEntry: JournalEntry {
        get { editorFeatureState.selectedEntry }
        set { updateEditorFeatureState { $0.selectedEntry = newValue } }
    }

    /// Why only the selected entry cannot be saved to iCloud right now; the
    /// rest of the journal stays writable. Reads the per-entry issues of the
    /// latest snapshot first (refreshed on every reload), then the last
    /// inspection's holds.
    var selectedEntryHold: JournalProductionEntryHold.Reason? {
        guard let logicalID = versionedState.logicalID(
            storageID: selectedEntry.id
        ) else { return nil }
        let kinds = Set(
            versionedState.issues.filter { $0.entryID == logicalID }.map(\.kind)
        )
        if kinds.contains(.branchConflict) { return .branchConflict }
        if kinds.contains(.canonicalDivergence) { return .divergence }
        if kinds.contains(.syncPending) { return .arriving }
        return productionAccessSnapshot?.entryHolds
            .first { $0.entryID == logicalID }?.reason
    }

    private(set) var hasUnsavedEditorDraft: Bool {
        get { editorFeatureState.hasUnsavedDraft }
        set { updateEditorFeatureState { $0.hasUnsavedDraft = newValue } }
    }

    var lastSavedAt: Date? {
        get { editorFeatureState.lastSavedAt }
        set { updateEditorFeatureState { $0.lastSavedAt = newValue } }
    }

    var dayMedia: [MediaRef] {
        get { mediaFeatureState.dayMedia }
        set { updateMediaFeatureState { $0.dayMedia = newValue } }
    }

    var permissionState: PhotoPermissionState {
        get { mediaFeatureState.permissionState }
        set { updateMediaFeatureState { $0.permissionState = newValue } }
    }

    var isLoadingDayMedia: Bool {
        get { mediaFeatureState.isLoadingDayMedia }
        set { updateMediaFeatureState { $0.isLoadingDayMedia = newValue } }
    }

    var isRequestingPhotoPermission: Bool {
        get { mediaFeatureState.isRequestingPhotoPermission }
        set { updateMediaFeatureState { $0.isRequestingPhotoPermission = newValue } }
    }

    var lastMediaRefreshAt: Date? {
        get { mediaFeatureState.lastRefreshAt }
        set { updateMediaFeatureState { $0.lastRefreshAt = newValue } }
    }

    var externalRootPath: String {
        get { settingsFeatureState.externalRootPath }
        set {
            updateSettingsFeatureState {
                $0.reduce(.setExternalRootPath(newValue))
            }
        }
    }

    var externalBackupPath: String {
        get { settingsFeatureState.externalBackupPath }
        set {
            updateSettingsFeatureState {
                $0.reduce(.setExternalBackupPath(newValue))
            }
        }
    }

    var hasExternalBackupFolderAccess: Bool {
        externalBackupRootURL != nil
    }

    var isScanningExternalMedia: Bool {
        get { settingsFeatureState.isScanningExternalMedia }
        set {
            updateSettingsFeatureState {
                $0.reduce(.setScanningExternalMedia(newValue))
            }
        }
    }

    var isBackingUpJournal: Bool {
        get { settingsFeatureState.isBackingUpJournal }
        set {
            updateSettingsFeatureState {
                $0.reduce(.setBackingUpJournal(newValue))
            }
        }
    }

    var journalFolderHealth: JournalFolderHealth {
        get { settingsFeatureState.journalFolderHealth }
        set {
            updateSettingsFeatureState {
                $0.reduce(.setJournalFolderHealth(newValue))
            }
        }
    }

    private func updateEditorFeatureState(
        _ update: (inout JournalEditorFeatureState) -> Void
    ) {
        featureStateStore.updateEditor(update)
    }

    private func updateMediaFeatureState(
        _ update: (inout JournalMediaFeatureState) -> Void
    ) {
        featureStateStore.updateMedia(update)
    }

    private func updateSettingsFeatureState(
        _ update: (inout JournalSettingsFeatureState) -> Void
    ) {
        featureStateStore.updateSettings(update)
    }

    private func activeWritableRepositorySession()
        -> JournalRepositorySession?
    {
        guard rootCoordinator.snapshot().currentSession != nil,
              let journalRepositoryRootID,
              let repositorySession,
              repositoryWriterAvailability == .writable,
              repositorySession.capabilities.contains(.write),
              repositorySession.namespace.legacyRootID
                == journalRepositoryRootID,
              repositorySession.id.opaqueScopeDigest
                == journalRepositoryRootID.opaqueValue else {
            return nil
        }
        let gate = mutationAdmissionGate.snapshot()
        guard gate.session == repositorySession.id,
              gate.isOpen else {
            return nil
        }
        return repositorySession
    }

    var canMutateJournal: Bool {
        activeWritableRepositorySession() != nil
    }

    /// Timeline of writer setup, printed to the console of a tethered
    /// device. Content-free: phases, counts and durations only.
    nonisolated static let writerTraceEnabled =
        ProcessInfo.processInfo.environment["LOCALJOURNAL_WRITER_TRACE"] == "1"
    private let writerTraceStart = ProcessInfo.processInfo.systemUptime

    private var writerTraceLines: [String] = []
    private var writerDiagnosticsPublishTask: Task<Void, Never>?
    private var writerDiagnosticsLastPublishedAt: Date?

    func writerTrace(_ message: @autoclosure () -> String) {
        let text = message()
        let elapsed = ProcessInfo.processInfo.systemUptime - writerTraceStart
        let line = String(format: "[+%.1fs] ", elapsed) + text
        writerTraceLines.append(line)
        if writerTraceLines.count > 160 {
            writerTraceLines.removeFirst(writerTraceLines.count - 160)
        }
        if Self.writerTraceEnabled { print("[WT] " + line) }
        scheduleWriterDiagnosticsPublish()
    }

    /// Publishes a content-free snapshot of this device's writer and sync
    /// state to a hidden folder next to the journal in the iCloud container,
    /// so a device that cannot be inspected directly can still be diagnosed
    /// from another one. No entry titles, bodies, or paths.
    private func scheduleWriterDiagnosticsPublish() {
        guard writerDiagnosticsPublishTask == nil else { return }
        writerDiagnosticsPublishTask = Task { @MainActor [weak self] in
            try? await self?.scheduler.sleep(nanoseconds: 2_000_000_000)
            guard let self else { return }
            self.writerDiagnosticsPublishTask = nil
            self.publishWriterDiagnostics()
        }
    }

    func publishWriterDiagnostics() {
        guard let identity = appInstallIdentity,
              JournalStore.isAppICloudContainerRoot(store.rootURL) else { return }
        let now = clock.now()
        writerDiagnosticsLastPublishedAt = now
        let scan = journalICloudUploadScan
        let info = Bundle.main.infoDictionary ?? [:]
        let snapshot = productionAccessSnapshot
        var report: [String: Any] = [
            "generatedAt": ISO8601DateFormatter().string(from: now),
            "version": info["CFBundleShortVersionString"] as? String ?? "?",
            "build": info["CFBundleVersion"] as? String ?? "?",
            "install": String(identity.deviceIdentityDigest.prefix(8)),
            "canMutateJournal": canMutateJournal,
            "writerDiagnostic": writerUnavailableDiagnostic,
            "writerAvailability": String(describing: repositoryWriterAvailability),
            "mutationService": productionMutationServiceDiagnostic,
            "phase": snapshot.map { String(describing: $0.phase) } ?? "none",
            "blockers": snapshot.map { String(describing: $0.blockers).prefix(400).description } ?? "none",
            "setupFailure": lastProductionSetupFailure ?? "",
            "isUpdatingProductionAccess": isUpdatingProductionAccess,
            "preparationRunning": productionWritingPreparationTask != nil,
            "retryAttempt": productionWritingRetryAttempt,
            "safetyLevel": String(describing: journalSafetyStatus.level),
            "safetyReason": String(describing: journalSafetyStatus.reason).prefix(200).description,
            "isLoadingJournal": isLoadingJournal,
            "isOffline": isNetworkOffline,
            "hasICloudAccount": hasICloudAccount,
            "queuedMediaRemovals": queuedMediaRemovals.values.reduce(0) { $0 + $1.count },
            "trace": writerTraceLines
        ]
        if let scan {
            report["scan"] = [
                "scannedAt": ISO8601DateFormatter().string(from: scan.scannedAt),
                "ubiquitous": scan.ubiquitousFileCount,
                "local": scan.localFileCount,
                "pendingFiles": scan.pendingFileCount,
                "pendingEntries": scan.pendingEntryCount,
                "pendingSharedFiles": scan.pendingSharedFileCount,
                "pendingSharedNames": scan.pendingSharedFileNames,
                "pendingEntryIDs": Array(scan.pendingFilesByEntryStorageID.keys.sorted().prefix(12)),
                "uploadErrors": scan.uploadErrorsByEntryStorageID.count
            ] as [String: Any]
        }
        let directory = store.rootURL.deletingLastPathComponent()
            .appendingPathComponent(".localjournal-diagnostics", isDirectory: true)
        let file = directory.appendingPathComponent(
            String(identity.deviceIdentityDigest.prefix(8)) + ".json"
        )
        guard let data = try? JSONSerialization.data(
            withJSONObject: report,
            options: [.prettyPrinted, .sortedKeys]
        ) else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Which part of `activeWritableRepositorySession()` is missing, for the
    /// safety page's Details when no blocker or setup error explains it.
    var writerUnavailableDiagnostic: String {
        var parts: [String] = []
        if rootCoordinator.snapshot().currentSession == nil {
            parts.append("journal folder not open")
        }
        if journalRepositoryRootID == nil { parts.append("journal not bound") }
        if let repositorySession {
            if !repositorySession.capabilities.contains(.write) {
                parts.append("read-only session")
            }
            if let journalRepositoryRootID,
               repositorySession.namespace.legacyRootID != journalRepositoryRootID
                || repositorySession.id.opaqueScopeDigest != journalRepositoryRootID.opaqueValue {
                parts.append("session for another folder")
            }
            let gate = mutationAdmissionGate.snapshot()
            if gate.session != repositorySession.id || !gate.isOpen {
                parts.append("writing paused while the journal reopens")
            }
        } else {
            parts.append("no repository session")
        }
        switch repositoryWriterAvailability {
        case .writable: break
        case .writerActivationRequired: parts.append("writer not activated")
        case .identityUnavailable: parts.append("app identity unavailable")
        }
        if let access = productionAccessSnapshot {
            parts.append("phase \(access.phase)\(access.isWritable ? " (writable)" : "")")
        } else {
            parts.append("no access check yet")
        }
        parts.append("mutation service \(productionMutationServiceDiagnostic)")
        return parts.joined(separator: "; ")
    }

    /// Metadata and media commands cannot be admitted while the mounted text
    /// draft is dirty. Menus use this boundary so an action never looks
    /// enabled only to be rejected after the user taps it.
    var canMutateSelectedEntryMetadata: Bool {
        canMutateJournal
            && !hasUnsavedEditorDraft
            && versionedState.entry(storageID: selectedEntry.id) != nil
    }

    /// Why Star, Media and the other metadata actions are greyed out right
    /// now, in words. iPhone menus have no other place to say it. `nil` when
    /// nothing is disabled for a reason the user should know about.
    var disabledMetadataActionsNote: String? {
        if !canMutateJournal {
            switch journalSafetyStatus.reason {
            case .iCloudUnavailable:
                return "Some actions need iCloud Drive. Sign in to iCloud in Settings."
            case .iCloudNotUsed:
                return nil
            default:
                return "Some actions are available once iCloud finishes connecting. (\(writerUnavailableDiagnostic))"
            }
        }
        if hasUnsavedEditorDraft {
            return "Save this entry to use Star and Media."
        }
        return nil
    }

    var canMutateSelectedEntryMedia: Bool {
        if isEditingFirstInstallDraft { return true }
        return canMutateSelectedEntryMetadata
    }

    func canMoveEntryToTrash(_ entry: JournalEntry) -> Bool {
        if firstInstallDrafts.contains(where: {
            !$0.isTrashed && $0.entryID.description == entry.id
        }) {
            return true
        }
        return canMutateJournal
            && !hasUnsavedEditorDraft
            && versionedState.entry(storageID: entry.id) != nil
    }

    func canMutateTrashEntry(_ entry: JournalEntry) -> Bool {
        if firstInstallDrafts.contains(where: {
            $0.isTrashed && $0.entryID.description == entry.id
        }) {
            return true
        }
        guard canMutateJournal,
              !hasUnsavedEditorDraft,
              let base = versionedState.entry(storageID: entry.id) else {
            return false
        }
        return base.entry.sidecar.isTrashed
    }

    var canMutateSelectedTrashEntries: Bool {
        canMutateCapturedTrashEntries(capturedSelectedTrashLifecycleTargets())
    }

    /// Selection actions are admitted only when the whole frozen selection is
    /// one supported lifecycle domain. A first-install draft and canonical
    /// files must never be partially mutated by one toolbar command.
    var canMoveSelectedEntriesToTrash: Bool {
        canMoveCapturedEntriesToTrash(capturedSelectedActiveLifecycleTargets())
    }

    /// Text editing is allowed as soon as the selected canonical entry has
    /// materialized and the independent app-local recovery store is bound to
    /// this journal root. Canonical iCloud mutation may still be unavailable;
    /// in that case the editor checkpoints into `JournalDraftRecoveryStore`
    /// and promotes the exact-base draft when the writer becomes ready.
    var canProtectLocalDraft: Bool {
        guard rootCoordinator.snapshot().currentSession != nil,
              journalRepositoryRootID != nil,
              draftRecoveryStore != nil,
              !draftRecoveryRequiresRestart else {
            return false
        }
        return true
    }

    var isProductionAccessWaitingForICloud: Bool {
        guard let productionAccessSnapshot else { return false }
        return productionAccessSnapshot.blockers.contains(
            where: \.isTransientICloudWait
        )
    }

    var isEditingFirstInstallDraft: Bool {
        guard let selectedFirstInstallDraftID else { return false }
        return selectedEntry.id == selectedFirstInstallDraftID.description
    }

    var canEditSelectedEntry: Bool {
        ((canMutateJournal || canProtectLocalDraft)
            && !isSelectedTimelineCatalogPlaceholder)
            || isEditingFirstInstallDraft
    }

    var isSelectedTimelineCatalogPlaceholder: Bool {
        timelineCatalogPendingStorageIDs.contains(selectedEntry.id)
    }

    func isTimelinePlaceholder(_ entry: JournalEntry) -> Bool {
        timelineCatalogPendingStorageIDs.contains(entry.id)
    }

    /// A cached section is presentation state and can briefly outlive a
    /// lifecycle commit. Resolve membership against the mounted repository
    /// identity so an active Timeline never keeps rendering an entry whose
    /// current revision is already in Trash.
    func isCurrentlyActiveTimelineEntry(_ entry: JournalEntry) -> Bool {
        if isTimelinePlaceholder(entry) {
            return !entry.sidecar.isTrashed
                && entries.contains { $0.id == entry.id }
        }
        let target = mountedLifecycleTarget(for: entry)
        guard let current = mountedEntry(for: target) else { return false }
        return !current.sidecar.isTrashed
    }

    /// An index row is an inventory promise, not an entry that can be mounted
    /// in the editor. Raise its exact pair above background hydration without
    /// exposing the synthetic title/body as user content.
    @discardableResult
    func requestTimelinePlaceholderDownload(_ entry: JournalEntry) -> Bool {
        guard isTimelinePlaceholder(entry) else { return false }
        iCloudEntryHydrationCoordinator?.prioritize(storageID: entry.id)
        statusMessage = "Downloading this entry from iCloud…"
        return true
    }

    var hasFirstInstallDraftForToday: Bool {
        let today = Calendar.current.startOfDay(for: clock.now())
        let fingerprint = Self.currentICloudIdentityFingerprint()
        return firstInstallDrafts.contains {
            isReopenableFirstInstallDraft($0, currentFingerprint: fingerprint)
                && Calendar.current.isDate($0.date, inSameDayAs: today)
        }
    }

    /// Drafts the date-based paths (Write Today, prompts, calendar taps) may
    /// reopen. Never another account's draft, and never one whose writing is
    /// already settled in its canonical entry: that entry is the one to open,
    /// or the stale draft would shadow newer canonical text.
    private func isReopenableFirstInstallDraft(
        _ record: JournalFirstInstallDraftRecord,
        currentFingerprint: String?
    ) -> Bool {
        guard !record.isTrashed,
              !Self.isFirstInstallDraft(
                record,
                fromOtherICloudAccountThan: currentFingerprint
              )
        else { return false }
        guard record.canonicalCommit != nil,
              let canonical = versionedState.entry(logicalID: record.entryID)
        else { return true }
        switch record.canonicalDispositionAgainstCommittedVersion(canonical) {
        case .alreadySynchronized, .supersededByCanonical:
            return false
        case .mergeMissingMedia, .updateExactCommittedBase,
             .preserveAsConflictCopy:
            return true
        }
    }

    var firstInstallDraftActionTitle: String {
        hasFirstInstallDraftForToday ? "Continue Writing" : "Write Today"
    }

    var selectedEntryIDs: Set<String> {
        get { entriesFeatureState.selectedEntryIDs }
        set {
            updateEntriesFeatureState {
                $0.reduce(.setSelectedEntryIDs(newValue))
            }
        }
    }

    var searchText: String {
        get { entriesFeatureState.searchText }
        set {
            guard newValue != entriesFeatureState.searchText else { return }
            updateEntriesFeatureState { $0.reduce(.setSearchText(newValue)) }
            scheduleSearchQueryIfNeeded()
        }
    }

    var entryListFilter: EntryListFilter {
        get { entriesFeatureState.listFilter }
        set {
            updateEntriesFeatureState { $0.reduce(.setListFilter(newValue)) }
        }
    }

    var selectedTag: String? {
        get { entriesFeatureState.selectedTag }
        set {
            updateEntriesFeatureState { $0.reduce(.setSelectedTag(newValue)) }
        }
    }

    var isShowingTodayMemories: Bool {
        get { memoriesFeatureState.isPresented }
        set {
            if newValue {
                updateEntriesFeatureState { $0.reduce(.prepareForMemories) }
                updateMemoriesFeatureState {
                    $0.reduce(.show(anchorDate: selectedDate))
                }
            } else {
                updateMemoriesFeatureState { $0.reduce(.hide) }
            }
        }
    }

    var journalBrowseMode: JournalBrowseMode {
        get { entriesFeatureState.browseMode }
        set {
            guard newValue != entriesFeatureState.browseMode else { return }
            updateEntriesFeatureState { $0.reduce(.setBrowseMode(newValue)) }
            preferences.setJournalBrowseMode(newValue)
        }
    }

    var isShowingTrash: Bool {
        get { entriesFeatureState.showsTrash }
        set {
            updateEntriesFeatureState { $0.reduce(.setShowsTrash(newValue)) }
            if newValue {
                updateMemoriesFeatureState { $0.reduce(.hide) }
            }
        }
    }

    private func updateEntriesFeatureState(
        _ update: (inout JournalEntriesFeatureState) -> Void
    ) {
        featureStateStore.updateEntries(update)
    }

    private func updateMemoriesFeatureState(
        _ update: (inout JournalMemoriesFeatureState) -> Void
    ) {
        featureStateStore.updateMemories(update)
    }

    func showJournalEntries() {
        updateEntriesFeatureState { $0.reduce(.showJournal) }
        updateMemoriesFeatureState { $0.reduce(.hide) }
    }

    /// User-initiated navigation must not unmount an editor whose latest
    /// draft has not reached a durable save terminal. Programmatic projection
    /// setup can continue to use `showJournalEntries()` directly.
    @discardableResult
    func showJournalEntriesIfSafe() -> Bool {
        guard canLeaveCurrentEditorDraft() else { return false }
        showJournalEntries()
        return true
    }

    private func showTodayMemoriesState(anchorDate: Date) {
        updateEntriesFeatureState { $0.reduce(.prepareForMemories) }
        updateMemoriesFeatureState {
            $0.reduce(.show(anchorDate: anchorDate))
        }
    }

    private func traceStartup(_ message: String) {
        #if os(iOS)
        #if DEBUG
        print("LOCALJOURNAL_STARTUP_TRACE \(message)")
        #endif
        #endif
    }

    init(
        store: JournalStore? = nil,
        mediaLibrary: PhotoKitMediaLibrary = PhotoKitMediaLibrary(),
        preferences: AppJournalPreferences = AppJournalPreferences(),
        clock: any JournalRepositoryClock = SystemJournalRepositoryClock(),
        scheduler: any JournalScheduler = SystemJournalScheduler()
    ) {
        let initialSelectionDate = Calendar.current.startOfDay(for: clock.now())
        let configuredExternalBackupRoot = preferences.configuredExternalBackupRoot()
        self.preferences = preferences
        self.clock = clock
        self.scheduler = scheduler
        isLocationSurfacesEnabled = preferences.locationSurfacesEnabled
        featureStateStore = JournalFeatureStateStore(
            editor: JournalEditorFeatureState(
                selectedDate: initialSelectionDate,
                selectedEntry: JournalEntry(date: initialSelectionDate)
            ),
            entries: JournalEntriesFeatureState(
                // UI-test journal fixtures are process-owned, but cfprefsd is
                // user-scoped on macOS. Do not let a prior local-app Photos or
                // Map preference hide the exact fixture under test.
                // On iPhone the Journal tab always opens on List; Calendar,
                // Media and Map are places you visit, not a saved home.
                browseMode: Self.usesUITestLocalJournalRoot || Self.opensJournalOnList
                    ? .timeline
                    : preferences.journalBrowseMode
            ),
            memories: JournalMemoriesFeatureState(
                anchorDate: initialSelectionDate
            ),
            settings: JournalSettingsFeatureState(
                externalRootPath: preferences.externalMediaRootPath,
                externalBackupPath: configuredExternalBackupRoot?.url.path
                    ?? preferences.externalBackupRootPath
            )
        )
        let initialStore: JournalStore
        let initialBookmark: Data?
        let bootstrapNormalization: BootstrapJournalRootNormalization?
        if let store {
            initialStore = store
            initialBookmark = nil
            bootstrapNormalization = nil
        } else if let configuredRoot = preferences.configuredJournalRoot() {
            if Self.shouldDeferStoredICloudRootUntilContainerResolution(
                configuredRoot.url
            ) {
                // An iOS ubiquity container is a runtime capability, not a
                // durable absolute path. Opening a path saved by a previous
                // launch before `url(forUbiquityContainerIdentifier:)`
                // resolves can bind the repository to an empty placeholder
                // directory. Start from local Documents for first paint; the
                // async startup gate resolves and transitions to the signed
                // iCloud container before loading the user's journal.
                initialStore = JournalStore(
                    rootURL: Self.defaultJournalRootURL(),
                    deviceName: Self.appDeviceName
                )
                initialBookmark = nil
                bootstrapNormalization = nil
            } else if Self.isProtectedOfficialJournalRoot(configuredRoot.url) {
                // A local build must never bootstrap against the official app's
                // root. Keep the unsafe defaults untouched until a structured
                // transition has loaded and applied the safe managed root.
                initialStore = JournalStore(
                    rootURL: Self.defaultJournalRootURL(),
                    deviceName: Self.appDeviceName
                )
                initialBookmark = nil
                bootstrapNormalization = .unsafeProtectedConfiguration
            } else {
                initialStore = JournalStore(
                    rootURL: configuredRoot.url,
                    deviceName: Self.appDeviceName
                )
                initialBookmark = configuredRoot.bookmarkData
                if Self.needsLegacyRootNormalization(configuredRoot.url) {
                    bootstrapNormalization = .legacyOrStaleRoot
                } else if configuredRoot.bookmarkIsStale,
                          let bookmarkData = configuredRoot.bookmarkData {
                    bootstrapNormalization = .staleBookmark(bookmarkData)
                } else {
                    bootstrapNormalization = nil
                }
            }
        } else {
            initialStore = JournalStore(
                rootURL: Self.defaultJournalRootURL(),
                deviceName: Self.appDeviceName
            )
            initialBookmark = nil
            bootstrapNormalization = nil
        }
        let requiresInitialScope = initialBookmark != nil
            && Self.customJournalRootsRequireSecurityScope
        let initialLease: AppJournalRootLease
        let initialScopeUnavailable: Bool
        do {
            initialLease = try AppJournalRootLease(
                url: initialStore.rootURL,
                requiresSecurityScope: requiresInitialScope
            )
            initialScopeUnavailable = false
        } catch {
            initialLease = AppJournalRootLease(nonScopedURL: initialStore.rootURL)
            initialScopeUnavailable = true
        }
        self.store = initialStore
        self.mediaLibrary = mediaLibrary
        self.mediaHydrationCoordinator = MediaHydrationCoordinator(
            hydrator: mediaLibrary,
            maximumConcurrentHydrations: 3
        )
        // The installed behavior probe owns an ephemeral journal root. It
        // must not seed the persistent cache used by an ordinary local app;
        // search-cache behavior already has dedicated Core performance and
        // correctness gates.
        #if UI_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_INSTALLED_BEHAVIOR_PROBE"
        ] == "1",
           ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"
           ]?.isEmpty == false {
            self.searchCache = nil
        } else {
            self.searchCache = try? SearchCache(url: SearchCache.defaultURL())
        }
        #else
        self.searchCache = try? SearchCache(url: SearchCache.defaultURL())
        #endif
        let installIdentity: JournalAppInstallIdentity?
        let installIdentityError: JournalAppInstallIdentityError?
        do {
            let supportBase = try Self.applicationSupportBaseURL()
            installIdentity = try JournalAppInstallIdentity.loadOrCreate(
                bundleIdentifier: Bundle.main.bundleIdentifier
                    ?? DaypostIdentity.bundleIdentifier("LocalJournal.unbundled"),
                applicationSupportBaseURL: supportBase
            )
            installIdentityError = nil
        } catch let error as JournalAppInstallIdentityError {
            installIdentity = nil
            installIdentityError = error
        } catch {
            installIdentity = nil
            installIdentityError = .ioFailure(code: EIO)
        }
        self.appInstallIdentity = installIdentity
        self.appInstallIdentityError = installIdentityError
        let initialRootID = JournalRootID(identityMaterial: "bootstrap:\(UUID().uuidString)")
        self.rootCoordinator = JournalRootCoordinator(
            initialRootID: initialRootID,
            initialLease: initialLease
        )
        self.mutationAdmissionGate = JournalSessionMutationGate(currentSession: nil)
        self.bootstrapRootScopeUnavailable = initialScopeUnavailable
        self.bootstrapRootNormalization = bootstrapNormalization
        self.bootstrapBookmarkData = initialBookmark
        #if os(macOS)
        if let configuredExternalBackupRoot,
           configuredExternalBackupRoot.bookmarkData != nil {
            do {
                externalBackupRootLease = try AppJournalRootLease(
                    url: configuredExternalBackupRoot.url,
                    requiresSecurityScope: true
                )
                externalBackupRootURL = configuredExternalBackupRoot.url
                if configuredExternalBackupRoot.bookmarkIsStale,
                   let refreshedBookmark = try? preferences
                    .makeExternalBackupRootBookmark(
                        for: configuredExternalBackupRoot.url
                    ) {
                    preferences.applyExternalBackupRoot(
                        url: configuredExternalBackupRoot.url,
                        bookmarkData: refreshedBookmark
                    )
                }
            } catch {
                externalBackupStatusMessage = "Backup folder access expired. Choose Backup Folder once to restore access."
            }
        } else if configuredExternalBackupRoot != nil {
            // Build 28 and earlier persisted only a path, which cannot restore
            // sandbox access after relaunch. Keep the path visible so the user
            // can reselect the same folder once and create a durable bookmark.
            externalBackupStatusMessage = "Choose Backup Folder once to restore durable access to this folder."
        }
        #else
        externalBackupRootURL = configuredExternalBackupRoot?.url
        #endif
        if !isLocationSurfacesEnabled, journalBrowseMode == .map {
            journalBrowseMode = .timeline
        }
        // Performance scenarios must select their projection before SwiftUI
        // creates an expensive remembered Map/Photos hierarchy. Reapplying the
        // same idempotent setup after `start()` still protects against later
        // preference changes in the dedicated gates.
        InstalledLaunchPerformanceProbe.shared.prepareScenarioIfNeeded(model: self)
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(.modelCreated)
    }

    var filteredEntries: [JournalEntry] {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let projectionKey = filteredEntryProjectionKey(searchText: trimmed)
        if filteredEntriesCache?.key == projectionKey {
            return filteredEntriesCache?.value ?? []
        }
        let currentFingerprint = Self.currentICloudIdentityFingerprint()
        let localDraftEntries = firstInstallDrafts.compactMap { record -> JournalEntry? in
            guard !record.isTrashed,
                  record.hasUserVisibleContent,
                  !Self.isFirstInstallDraft(
                    record,
                    fromOtherICloudAccountThan: currentFingerprint
                  ),
                  versionedState.entry(logicalID: record.entryID) == nil,
                  !entries.contains(where: { $0.id == record.entryID.description }) else {
                return nil
            }
            return firstInstallDraftEntry(record)
        }
        let locallyTrashedCanonicalStorageIDs = Set(
            firstInstallDrafts.compactMap { record -> String? in
                // A draft unchanged since its commit holds a stale Trash
                // state; the canonical entry (perhaps restored on a Mac)
                // owns it now.
                guard record.isTrashed,
                      !record.isUnchangedSinceCanonicalCommit,
                      let canonical = versionedState.entry(logicalID: record.entryID),
                      !canonical.entry.sidecar.isTrashed,
                      record.canonicalDispositionAgainstCommittedVersion(
                        canonical
                      )
                        != .preserveAsConflictCopy else {
                    return nil
                }
                return canonical.locator.storageBasename
            }
        )
        let locallyProtectedEntries = entries.map(
            applyingLocallyProtectedDraftIfAvailable
        )
        let canonicalEntriesByStorageID = Dictionary(
            uniqueKeysWithValues: entries.map { ($0.id, $0) }
        )
        let locallyProtectedStorageIDs = Set(
            locallyProtectedEntries.compactMap { entry -> String? in
                guard entry != canonicalEntriesByStorageID[entry.id] else {
                    return nil
                }
                return entry.id
            }
        )
        let scope = journalLibrary.validated(journalScope)
        let visibleSourceEntries = (locallyProtectedEntries.filter {
            !locallyTrashedCanonicalStorageIDs.contains($0.id)
                && !optimisticallyTrashedStorageIDs.contains($0.id)
        } + localDraftEntries).filter {
            journalLibrary.includes(membershipKey: $0.journalMembershipKey, in: scope)
        }
        let searched: [JournalEntry]
        if trimmed.isEmpty {
            searched = visibleSourceEntries
        } else if searchResultQuery == trimmed,
                  searchResultRootID == journalRepositoryRootID,
                  let searchResultEntryIDs {
            // The on-device first-install draft store is intentionally outside
            // the canonical search index. Match those few records directly so
            // writing remains discoverable before iCloud attaches.
            let localDraftIDs = Set(localDraftEntries.map(\.id))
                .union(locallyProtectedStorageIDs)
            searched = visibleSourceEntries.filter { entry in
                searchResultEntryIDs.contains(entry.id)
                    || (localDraftIDs.contains(entry.id)
                        && (entry.dateString.localizedCaseInsensitiveContains(trimmed)
                            || entry.title.localizedCaseInsensitiveContains(trimmed)
                            || entry.body.localizedCaseInsensitiveContains(trimmed)))
            }
        } else {
            searched = visibleSourceEntries.filter {
                $0.dateString.localizedCaseInsensitiveContains(trimmed)
                || $0.title.localizedCaseInsensitiveContains(trimmed)
                || $0.body.localizedCaseInsensitiveContains(trimmed)
            }
        }
        let memoryFiltered = isShowingTodayMemories
            ? searched.filter { entry in
                let calendar = Calendar.current
                let anchorComponents = calendar.dateComponents([.month, .day], from: selectedDate)
                let entryComponents = calendar.dateComponents([.month, .day], from: entry.date)
                return anchorComponents.month == entryComponents.month
                    && anchorComponents.day == entryComponents.day
            }
            : searched
        let result = isShowingTodayMemories
            ? memoryFiltered
            : memoryFiltered
            .filter { journalBrowseMode.includes($0) }
            .filter { entryListFilter.includes($0) }
            .filter { entry in
                guard let selectedTag else { return true }
                return entry.tags.contains(selectedTag)
            }
        filteredEntriesCache = (projectionKey, result)
        return result
    }

    var filteredTrashEntries: [JournalEntry] {
        let localTrashEntries = visibleFirstInstallDraftTrashEntries
        let visibleTrashEntries = (trashEntries + localTrashEntries).sorted {
            if $0.date != $1.date { return $0.date > $1.date }
            return $0.id > $1.id
        }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return visibleTrashEntries
        }
        return visibleTrashEntries.filter {
            $0.dateString.localizedCaseInsensitiveContains(trimmed)
            || $0.title.localizedCaseInsensitiveContains(trimmed)
            || $0.body.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var visibleFirstInstallDraftTrashEntries: [JournalEntry] {
        let currentFingerprint = Self.currentICloudIdentityFingerprint()
        return firstInstallDrafts.compactMap { record -> JournalEntry? in
            guard record.isTrashed,
                  record.hasUserVisibleContent,
                  !record.isUnchangedSinceCanonicalCommit,
                  !Self.isFirstInstallDraft(
                    record,
                    fromOtherICloudAccountThan: currentFingerprint
                  ),
                  versionedState.entry(logicalID: record.entryID)?
                    .entry.sidecar.isTrashed != true else {
                return nil
            }
            return firstInstallDraftEntry(record)
        }
    }

    private func scheduleSearchQueryIfNeeded(debounce: Bool = true) {
        searchQueryTask?.cancel()
        searchQueryTask = nil
        if searchQueryGeneration < UInt64.max {
            searchQueryGeneration += 1
        }
        let generation = searchQueryGeneration
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty,
              let cache = searchCache,
              let rootID = journalRepositoryRootID,
              searchCacheRootID == rootID else {
            publishSearchResults(nil, query: "", rootID: nil)
            return
        }
        let limit = max(entries.count, 1)
        let scheduler = scheduler
        searchQueryTask = Task { [weak self] in
            if debounce {
                do {
                    try await scheduler.sleep(for: .milliseconds(120))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let rows = await Task.detached(priority: .userInitiated) {
                try? cache.search(query, limit: limit)
            }.value
            guard let self,
                  !Task.isCancelled,
                  self.searchQueryGeneration == generation,
                  self.searchText.trimmingCharacters(in: .whitespacesAndNewlines) == query,
                  self.journalRepositoryRootID == rootID,
                  self.searchCacheRootID == rootID,
                  let rows else { return }
            self.publishSearchResults(
                Set(rows.map(\.entryID)),
                query: query,
                rootID: rootID
            )
        }
    }

    private func invalidateSearchProjection() {
        searchCacheRootID = nil
        searchQueryTask?.cancel()
        searchQueryTask = nil
        if searchQueryGeneration < UInt64.max {
            searchQueryGeneration += 1
        }
        publishSearchResults(nil, query: "", rootID: nil)
    }

    private func publishSearchResults(
        _ entryIDs: Set<String>?,
        query: String,
        rootID: JournalRootID?
    ) {
        guard searchResultEntryIDs != entryIDs
                || searchResultQuery != query
                || searchResultRootID != rootID else { return }
        searchResultEntryIDs = entryIDs
        searchResultQuery = query
        searchResultRootID = rootID
        if searchResultGeneration < UInt64.max {
            searchResultGeneration += 1
        }
    }

    private func filteredEntryProjectionKey(
        searchText: String? = nil
    ) -> FilteredEntryProjectionKey {
        FilteredEntryProjectionKey(
            entriesGeneration: entriesProjectionGeneration,
            firstInstallDraftsGeneration: firstInstallDraftsProjectionGeneration,
            draftRecoveryGeneration: draftRecoveryChangeGeneration,
            searchText: searchText
                ?? self.searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            searchResultGeneration: searchResultGeneration,
            browseMode: journalBrowseMode.rawValue,
            listFilter: entryListFilter.rawValue,
            selectedTag: selectedTag,
            showsMemories: isShowingTodayMemories,
            anchorDay: DateFormatting.dayString(from: selectedDate),
            journalScope: journalScope.storageValue,
            journalLibraryGeneration: journalLibraryGeneration
        )
    }

    /// Overlays the newest exact-base local checkpoint on the timeline while
    /// its canonical iCloud save is pending. The versioned repository remains
    /// untouched; this is presentation only, so a newer remote revision still
    /// routes through the existing conflict-safe recovery path.
    private func applyingLocallyProtectedDraftIfAvailable(
        to entry: JournalEntry
    ) -> JournalEntry {
        guard !isTimelinePlaceholder(entry),
              let rootID = journalRepositoryRootID,
              let version = versionedState.entry(storageID: entry.id),
              let record = draftRecoveryRecords
                .filter({
                    $0.rootID == rootID
                        && !$0.marksCleanBaseline
                        && $0.entryID == version.id
                        && $0.baseRevision == version.revision
                })
                .max(by: {
                    if $0.generation != $1.generation {
                        return $0.generation < $1.generation
                    }
                    return $0.updatedAt < $1.updatedAt
                }) else {
            return entry
        }
        var sidecar = entry.sidecar
        sidecar.title = record.title.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        sidecar.updatedAt = max(sidecar.updatedAt, record.updatedAt)
        return JournalEntry(
            date: entry.date,
            body: record.body,
            sidecar: sidecar,
            entryID: entry.id
        )
    }

    private var locationProjectionKey: LocationProjectionKey {
        LocationProjectionKey(
            filtered: filteredEntryProjectionKey(),
            locationNamesGeneration: locationNamesGeneration,
            isEnabled: isLocationSurfacesEnabled
        )
    }

    var shouldExposeUITestSelectOtherEntryControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_DIRTY_SELECTION"] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
            && entries.contains(where: { $0.id != selectedEntry.id })
        #else
        false
        #endif
    }

    var shouldExposeUITestRootCloseTimeoutControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT"
        ] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
        #else
        false
        #endif
    }

    var shouldExposeUITestTimelineRootFenceControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE"
        ] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
            && versionedState.entry(storageID: selectedEntry.id) != nil
        #else
        false
        #endif
    }

    var shouldExposeUITestDraftRecoveryBarrierControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_RETURN_BARRIER"
        ] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
        #else
        false
        #endif
    }

    var shouldExposeUITestDraftRecoveryObservability: Bool {
        #if UI_TEST_SUPPORT
        (ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_OBSERVABILITY"
        ] == "1" || shouldExposeUITestDraftRecoveryBarrierControl)
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
        #else
        false
        #endif
    }

    var shouldExposeUITestDraftRecoveryDiscardFloorControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_DISCARD_FLOOR"
        ] == "1"
            && shouldExposeUITestDraftRecoveryBarrierControl
        #else
        false
        #endif
    }

    var shouldExposeUITestMetadataAdmissionBarrierControl: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_METADATA_ADMISSION_BARRIER"
        ] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
        #else
        false
        #endif
    }

    #if UI_TEST_SUPPORT
    private var shouldHoldUITestPendingTerminalAtBarrier: Bool {
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_BARRIER"
        ] == "1"
            && Self.isIsolatedUITestJournalRoot(store.rootURL)
    }

    var shouldExposeUITestOrphanedTimelineInventoryInjection: Bool {
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return false }
        guard let expectedSession = rootCoordinator.snapshot().currentSession,
              rootCoordinator.isCurrent(expectedSession),
              let expectedRepositoryRootID = journalRepositoryRootID
        else { return false }
        _ = expectedRepositoryRootID
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY"
        ] == "1"
            && ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY_MANUAL_RELEASE"
            ] == "1"
            && uiTestOrphanedTimelineInventorySession == nil
            && uiTestOrphanedTimelineInventoryRepositoryRootID == nil
            && uiTestOrphanedTimelineInventoryTask == nil
            && !isUITestOrphanedTimelineInventoryWaiting
    }

    #endif

    var shouldDisableAutosaveForUITesting: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_AUTOSAVE_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE"
        ] == "1"
        #else
        return false
        #endif
    }

    var shouldExposeUITestSaveEntryCallCount: Bool {
        #if UI_TEST_SUPPORT
        shouldExposeUITestDraftRecoveryObservability
            || shouldInjectUITestDraftRecoverySaveFailure()
            || shouldInjectUITestDraftLeaseIndeterminate()
            || (
                ProcessInfo.processInfo.environment[
                    "LOCALJOURNAL_UI_TEST_SAVE_CALLBACK_COUNT"
                ] == "1"
                    && Self.isIsolatedUITestJournalRoot(store.rootURL)
            )
        #else
        false
        #endif
    }

    var currentJournalRootID: JournalRootID? {
        rootCoordinator.snapshot().currentSession?.rootID
    }

    var draftRecoveryRequiresRestart: Bool {
        if case .requiresRestart = draftRecoveryHealth { return true }
        return false
    }

    func selectOtherEntryForUITest() async {
        #if UI_TEST_SUPPORT
        guard shouldExposeUITestSelectOtherEntryControl else { return }
        let candidates = entries.filter { $0.id != selectedEntry.id }
        let requestedTitle = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_OTHER_ENTRY_TITLE"
        ]
        let other = requestedTitle.flatMap { requestedTitle in
            candidates.first { $0.title == requestedTitle }
        } ?? candidates.first
        guard let other else { return }
        await select(entry: other)
        #else
        return
        #endif
    }

    func forceRootCloseDrainTimeoutForUITest() async {
        #if UI_TEST_SUPPORT
        guard shouldExposeUITestRootCloseTimeoutControl,
              repositorySession != nil,
              let repositorySessionID = repositorySession?.id,
              let heldAdmission = mutationAdmissionGate.acquire(
                  for: repositorySessionID
              )
        else { return }
        let gate = mutationAdmissionGate
        let configuredDelayMilliseconds = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_HELD_ADMISSION_DELAY_MS"
        ].flatMap(UInt64.init)
        let delayMilliseconds = min(
            max(configuredDelayMilliseconds ?? 1_000, 50),
            10_000
        )
        let delayedRelease = Task {
            try? await scheduler.sleep(
                nanoseconds: delayMilliseconds * 1_000_000
            )
            gate.release(heldAdmission)
        }
        await closeJournalSession(reason: .rootDisconnected)
        _ = await delayedRelease.value
        #else
        return
        #endif
    }

#if UI_TEST_SUPPORT
    func forceTimelineRootFenceForUITest() async {
        guard shouldExposeUITestTimelineRootFenceControl,
              let target = entryMutationTarget(storageID: selectedEntry.id)
        else { return }
        let sourceRoot = store.rootURL.standardizedFileURL
        let cloneRoot = sourceRoot
            .deletingLastPathComponent()
            .appendingPathComponent(
                sourceRoot.lastPathComponent + "-TimelineClone",
                isDirectory: true
            )
        do {
            try copyTimelineRootFixtureForUITest(
                from: sourceRoot,
                to: cloneRoot
            )
        } catch {
            statusMessage = "Could not prepare the isolated timeline fence fixture."
            return
        }
        let injected = MediaRef(
            globalKey: "ui-test-timeline-root-fence",
            creationDate: target.base.entry.date,
            mediaType: .photo,
            filename: "timeline-root-fence.jpg"
        )
        let job = TimelineMediaIndexJob(
            target: target,
            date: target.base.entry.date,
            injectedRefsForUITesting: [injected]
        )
        let delayedIndex = Task { @MainActor [weak self] in
            await self?.indexTimelineMedia(job)
        }
        _ = await transitionJournalRoot(
            to: cloneRoot,
            bookmarkData: nil,
            defaultsIntent: .preserve,
            allowsMissingManagedRoot: false,
            successStatus: "Timeline root fence clone opened"
        )
        _ = await delayedIndex.value
    }

    private func copyTimelineRootFixtureForUITest(
        from sourceRoot: URL,
        to cloneRoot: URL
    ) throws {
        #if !SWIFT_PACKAGE
        try JournalFixtureClone.copyExclusively(
            from: sourceRoot,
            to: cloneRoot
        )
        #else
        _ = sourceRoot
        _ = cloneRoot
        throw JournalRepositorySupportError.isolatedTestingWriterUnavailable
        #endif
    }
#endif

    func releaseUITestDraftRecoveryBarrier() {
        let continuation = uiTestDraftRecoveryBarrierContinuation
        uiTestDraftRecoveryBarrierContinuation = nil
        isUITestDraftRecoveryBarrierWaiting = false
        continuation?.resume()
    }

    func discardDraftRecoveryAndReleaseBarrierForUITest(
        editorInstanceID: UUID,
        throughGeneration: UInt64
    ) async -> Bool {
        guard shouldExposeUITestDraftRecoveryDiscardFloorControl,
              isUITestDraftRecoveryBarrierWaiting,
              throughGeneration > 0,
              let rootID = journalRepositoryRootID
        else { return false }
        defer { releaseUITestDraftRecoveryBarrier() }
        let result = await Task.detached(priority: .utility) {
            Result {
                let independentStore = try JournalDraftRecoveryStore(rootID: rootID)
                _ = try independentStore.remove(
                    editorInstanceID: editorInstanceID,
                    throughGeneration: throughGeneration
                )
            }
        }.value
        guard journalRepositoryRootID == rootID else { return false }
        switch result {
        case .success:
            return true
        case .failure:
            statusMessage = "The isolated discard-floor fixture could not be completed."
            return false
        }
    }

    func releaseUITestMetadataAdmissionBarrier() {
        isUITestMetadataAdmissionBarrierWaiting = false
        uiTestMetadataAdmissionBarrier.release()
    }

    #if UI_TEST_SUPPORT
    func injectUITestOrphanedTimelineInventory() {
        guard shouldExposeUITestOrphanedTimelineInventoryInjection,
              let expectedSession = rootCoordinator.snapshot().currentSession,
              rootCoordinator.isCurrent(expectedSession),
              let expectedRepositoryRootID = journalRepositoryRootID,
              Self.isIsolatedUITestJournalRoot(store.rootURL),
              let rawID = UUID(
                uuidString: "30000000-0000-4000-8000-000000000002"
              ),
              let locator = try? StorageLocator.current(
                entryID: EntryID(rawValue: rawID),
                dateString: "2026-07-08"
              ) else { return }
        resetUITestOrphanedTimelineInventoryState()
        uiTestOrphanedTimelineInventorySession = expectedSession
        uiTestOrphanedTimelineInventoryRepositoryRootID = expectedRepositoryRootID
        isUITestOrphanedTimelineInventoryWaiting = true
        applyICloudEntryInventory(
            ICloudEntryInventorySnapshot(
                activeStorageIDs: [locator.storageBasename],
                trashedStorageIDs: []
            )
        )
    }

    func releaseUITestOrphanedTimelineInventory() {
        guard isUITestOrphanedTimelineInventoryWaiting,
              let expectedSession = uiTestOrphanedTimelineInventorySession,
              let expectedRepositoryRootID = uiTestOrphanedTimelineInventoryRepositoryRootID
        else {
            resetUITestOrphanedTimelineInventoryState()
            return
        }
        resetUITestOrphanedTimelineInventoryState()
        guard rootCoordinator.isCurrent(expectedSession),
              journalRepositoryRootID == expectedRepositoryRootID,
              Self.isIsolatedUITestJournalRoot(store.rootURL)
        else { return }
        applyTimelineCatalog(
            JournalTimelineCatalog(
                generatedAt: clock.now(),
                active: [],
                trash: []
            )
        )
    }
    #endif

    var selectedEntryCount: Int {
        selectedEntryIDs.isEmpty ? (selectedEntry.hasUserVisibleContent ? 1 : 0) : selectedEntryIDs.count
    }

    func isEntrySelected(_ entry: JournalEntry) -> Bool {
        selectedEntryIDs.isEmpty ? entry.id == selectedEntry.id : selectedEntryIDs.contains(entry.id)
    }

    var hasSelectedTrashEntry: Bool {
        isShowingTrash && selectedEntry.sidecar.isTrashed
    }

    var availableBrowseModes: [JournalBrowseMode] {
        JournalBrowseMode.allCases.filter { isLocationSurfacesEnabled || $0 != .map }
    }

    var availableTags: [EntryTagSummary] {
        if availableTagsCache?.generation == entriesProjectionGeneration {
            return availableTagsCache?.value ?? []
        }
        var counts: [String: Int] = [:]
        for tag in entries.flatMap(\.tags) {
            counts[tag, default: 0] += 1
        }
        let result = counts
            .map { EntryTagSummary(tag: $0.key, count: $0.value) }
            .sorted {
                if $0.count == $1.count {
                    return $0.tag < $1.tag
                }
                return $0.count > $1.count
            }
        availableTagsCache = (entriesProjectionGeneration, result)
        return result
    }

    var knownLocationSummaries: [LocationNameSummary] {
        let entryCandidates = entryCandidatesForLocationSummaries
        let located = entryCandidates.compactMap { entry -> (key: String, entry: JournalEntry)? in
            guard let key = entry.locationClusterKey else { return nil }
            return (key, entry)
        }
        let grouped = Dictionary(grouping: located) { $0.key }
        return grouped.compactMap { key, values in
            let sectionEntries = values.map(\.entry)
            let refs = sectionEntries.flatMap(\.locatedMediaRefs).filter { $0.locationClusterKey == key }
            guard let fallbackLabel = refs.first?.locationLabel else { return nil }
            let uniqueDays = Set(sectionEntries.map(\.dateString))
            return LocationNameSummary(
                clusterKey: key,
                name: locationNameByClusterKey[key] ?? "",
                fallbackLabel: fallbackLabel,
                entryCount: uniqueDays.count,
                mediaCount: refs.count
            )
        }
        .sorted { lhs, rhs in
            let titleOrder = lhs.displayTitle.localizedCaseInsensitiveCompare(rhs.displayTitle)
            if titleOrder == .orderedSame {
                return lhs.clusterKey < rhs.clusterKey
            }
            return titleOrder == .orderedAscending
        }
    }

    var filteredEntrySections: [EntryMonthSection] {
        let projectionKey = filteredEntryProjectionKey()
        if entrySectionsCache?.key == projectionKey {
            return entrySectionsCache?.value ?? []
        }
        if isShowingTodayMemories {
            let calendar = Calendar.current
            let grouped = Dictionary(grouping: filteredEntries) { entry in
                calendar.component(.year, from: entry.date)
            }
            let result = grouped.keys.sorted(by: >).map { year in
                let sectionEntries = grouped[year, default: []].sorted(by: Self.sortEntries)
                return EntryMonthSection(
                    id: "memory-\(year)",
                    title: memorySectionTitle(forYear: year),
                    entries: sectionEntries
                )
            }
            entrySectionsCache = (projectionKey, result)
            return result
        }

        let grouped = Dictionary(grouping: filteredEntries) { entry in
            let components = Calendar.current.dateComponents([.year, .month], from: entry.date)
            let year = components.year ?? 0
            let month = components.month ?? 0
            return String(format: "%04d-%02d", year, month)
        }

        let result = grouped.keys.sorted(by: >).map { key in
            let sectionEntries = grouped[key, default: []].sorted(by: Self.sortEntries)
            return EntryMonthSection(
                id: key,
                title: Self.monthTitle(for: key),
                entries: sectionEntries
            )
        }
        entrySectionsCache = (projectionKey, result)
        return result
    }

    private func memorySectionTitle(forYear year: Int) -> String {
        let anchorYear = Calendar.current.component(.year, from: selectedDate)
        let yearDistance = anchorYear - year
        switch yearDistance {
        case 0:
            return "This Year"
        case 1:
            return "One Year Ago"
        case 2...:
            return "\(yearDistance) Years Ago"
        default:
            return "\(year)"
        }
    }

    var filteredLocationSections: [EntryLocationSection] {
        guard isLocationSurfacesEnabled else { return [] }
        let projectionKey = locationProjectionKey
        if locationSectionsCache?.key == projectionKey {
            return locationSectionsCache?.value ?? []
        }
        let grouped = Dictionary(grouping: filteredEntries) { entry in
            entry.locationClusterKey ?? "unknown"
        }

        let result: [EntryLocationSection] = grouped.keys.sorted().compactMap { key in
            let sectionEntries = grouped[key, default: []].sorted(by: Self.sortEntries)
            guard
                let first = sectionEntries.first,
                let title = displayLocationTitle(forClusterKey: key, fallback: first.locationSummary)
            else {
                return nil
            }
            return EntryLocationSection(id: key, title: title, entries: sectionEntries)
        }
        locationSectionsCache = (projectionKey, result)
        return result
    }

    var filteredMapPoints: [EntryMapPoint] {
        guard isLocationSurfacesEnabled else { return [] }
        let projectionKey = locationProjectionKey
        if mapPointsCache?.key == projectionKey {
            return mapPointsCache?.value ?? []
        }
        let locatedEntries = filteredEntries.compactMap { entry -> (key: String, entry: JournalEntry, coordinate: EntryCoordinate)? in
            guard let key = entry.locationClusterKey, let coordinate = entry.primaryCoordinate else {
                return nil
            }
            return (key, entry, coordinate)
        }
        let grouped = Dictionary(grouping: locatedEntries) { $0.key }

        let result: [EntryMapPoint] = grouped.compactMap { key, values in
            guard let first = values.first else { return nil }
            let entries = values.map(\.entry).sorted(by: Self.sortEntries)
            return EntryMapPoint(
                id: key,
                title: displayLocationTitle(forClusterKey: key, fallback: entries.first?.locationSummary) ?? "Location",
                coordinate: first.coordinate,
                entries: entries
            )
        }
        .sorted { lhs, rhs in
            if lhs.latestDate == rhs.latestDate {
                return lhs.title < rhs.title
            }
            return lhs.latestDate > rhs.latestDate
        }
        mapPointsCache = (projectionKey, result)
        return result
    }

    private static func sortEntries(_ lhs: JournalEntry, _ rhs: JournalEntry) -> Bool {
        if lhs.date != rhs.date {
            return lhs.date > rhs.date
        }
        return lhs.entryID > rhs.entryID
    }

    func displayLocationTitle(for entry: JournalEntry) -> String? {
        guard isLocationSurfacesEnabled, let key = entry.locationClusterKey else { return nil }
        return namedLocationTitle(forClusterKey: key)
    }

    func displayLocationTitle(for ref: MediaRef) -> String? {
        guard isLocationSurfacesEnabled, let key = ref.locationClusterKey else { return nil }
        return namedLocationTitle(forClusterKey: key)
    }

    func displayLocationTitle(for summary: LocationNameSummary) -> String {
        displayLocationTitle(forClusterKey: summary.clusterKey, fallback: summary.fallbackLabel) ?? summary.fallbackLabel
    }

    /// Photos the person removed while writing was still starting. They are
    /// hidden at once and removed from the entry as soon as writing is ready.
    private(set) var queuedMediaRemovals: [String: [MediaRef]] = [:]
    private var isApplyingQueuedMediaRemovals = false
    /// Why the most recent `mutateEntry` returned false, in words the user
    /// can act on. Read right after the call; nil after a success.
    private var lastMediaMutationFailureReason: String?

    private var hiddenMediaIncludingQueued: [MediaRef] {
        selectedEntry.sidecar.hiddenMedia + (queuedMediaRemovals[selectedEntry.id] ?? [])
    }

    var visibleDayMedia: [MediaRef] {
        let hidden = hiddenMediaIncludingQueued
        return dayMedia.filter { ref in
            !hidden.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
        }
    }

    var entryBodyMedia: [MediaRef] {
        let hidden = hiddenMediaIncludingQueued
        var refs: [MediaRef] = []
        var seenKeys: Set<String> = []
        for ref in selectedEntry.sidecar.pinnedMedia + dayMedia {
            let key = ref.stableKey
            guard !hidden.contains(where: { $0.stableKey == key || $0.representsSameMedia(as: ref) }),
                  !seenKeys.contains(key),
                  !refs.contains(where: { $0.representsSameMedia(as: ref) })
            else { continue }
            seenKeys.insert(key)
            refs.append(ref)
        }
        return refs.sorted(by: Self.compareMediaChronologically)
    }

    func entryBodyPreviewMedia(limit: Int = 12) -> [MediaRef] {
        guard limit > 0 else { return [] }
        let hidden = hiddenMediaIncludingQueued
        let pinned = selectedEntry.sidecar.pinnedMedia
        var visible: [MediaRef] = []
        var seenKeys: Set<String> = []
        for ref in pinned + dayMedia {
            let key = ref.stableKey
            guard !hidden.contains(where: { $0.stableKey == key || $0.representsSameMedia(as: ref) }),
                  !seenKeys.contains(key),
                  !visible.contains(where: { $0.representsSameMedia(as: ref) })
            else { continue }
            seenKeys.insert(key)
            visible.append(ref)
        }

        let pinnedKeys = Set(pinned.map(\.stableKey))
        let pinnedVisible = visible.filter { pinnedKeys.contains($0.stableKey) }
        var result = Self.dedupMediaRefs(pinnedVisible)
        let remainingLimit = max(limit - result.count, 0)
        if remainingLimit > 0 {
            let candidates = visible.filter { ref in
                !result.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
            }
            result += MediaPreviewSelector.previewRefs(from: candidates, maxCount: remainingLimit)
        }
        return Array(result.prefix(limit))
    }

    private static func dedupMediaRefs(_ refs: [MediaRef]) -> [MediaRef] {
        var result: [MediaRef] = []
        var seenKeys: Set<String> = []
        for ref in refs {
            let key = ref.stableKey
            guard !seenKeys.contains(key),
                  !result.contains(where: { $0.representsSameMedia(as: ref) })
            else { continue }
            seenKeys.insert(key)
            result.append(ref)
        }
        return result
    }

    private static func compareMediaChronologically(_ lhs: MediaRef, _ rhs: MediaRef) -> Bool {
        switch (lhs.creationDate, rhs.creationDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate < rhsDate
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        default:
            return lhs.stableKey < rhs.stableKey
        }
    }

    var selectedDateTitle: String {
        selectedDate.formatted(date: .complete, time: .omitted)
    }

    var onThisDayEntries: [JournalEntry] {
        onThisDayEntries(for: selectedDate)
    }

    func onThisDayEntries(for date: Date) -> [JournalEntry] {
        let calendar = Calendar.current
        let normalizedDate = calendar.startOfDay(for: date)
        let selectedComponents = calendar.dateComponents([.month, .day], from: normalizedDate)
        let scope = journalLibrary.validated(journalScope)
        return entries
            .filter { journalLibrary.includes(membershipKey: $0.journalMembershipKey, in: scope) }
            .filter { entry in
                let components = calendar.dateComponents([.month, .day], from: entry.date)
                return components.month == selectedComponents.month
                    && components.day == selectedComponents.day
            }
            .sorted { $0.date > $1.date }
    }

    var journalStreakSummary: JournalStreakSummary {
        JournalStreakCalculator.summarize(entries: entries, through: selectedDate)
    }

    var storageSummary: String {
        let path = store.rootURL.path
        if JournalStore.isAppICloudContainerRoot(store.rootURL) {
            return "Daypost iCloud container"
        }
        #if os(macOS)
        if JournalStore.isLegacyVisibleICloudDriveRoot(store.rootURL) {
            return "Legacy iCloud Drive folder"
        }
        #endif
        if path.contains("Mobile Documents") || path.contains("CloudDocs") {
            return "iCloud Drive folder"
        }
        if path.contains("/Documents/LocalJournal") {
            return "Local app storage"
        }
        return "Local folder"
    }

    var buildModeSummary: String {
        #if os(iOS)
        return isFreeProvisioningBuild ? "iPhone local test build" : "iPhone iCloud build"
        #else
        return "Mac build"
        #endif
    }

    var syncSummary: String {
        #if os(iOS)
        if isFreeProvisioningBuild {
            if JournalStore.isAppICloudContainerRoot(store.rootURL) {
                return "Journal text syncs through the Daypost iCloud container"
            }
            return "Journal files stay local in this Free test build"
        }
        return JournalStore.isAppICloudContainerRoot(store.rootURL)
            ? "Journal text syncs through the Daypost iCloud container"
            : "Journal files are local until iCloud container is available"
        #else
        return JournalStore.isAppICloudContainerRoot(store.rootURL)
            ? "Journal text syncs through the Daypost iCloud container; Photos are read separately by date"
            : "Journal files only; Photos are read separately by date"
        #endif
    }

    #if os(iOS)
    private var usesUITestFirstInstallOfflineFixture: Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE"
        ] == "1"
        #else
        return false
        #endif
    }

    var isOfficialICloudJournalUnavailable: Bool {
        if usesUITestFirstInstallOfflineFixture {
            return true
        }
        return !isFreeProvisioningBuild
            && !Self.usesUITestLocalJournalRoot
            && !JournalStore.isAppICloudContainerRoot(store.rootURL)
    }
    #else
    var isOfficialICloudJournalUnavailable: Bool { false }
    #endif

    var isOfficialICloudJournalEmpty: Bool {
        #if os(iOS)
        return !isFreeProvisioningBuild
            && !Self.usesUITestLocalJournalRoot
            && JournalStore.isAppICloudContainerRoot(store.rootURL)
            && !isLoadingEntries
            && !isWaitingForInitialICloudEntries
            && entries.isEmpty
        #else
        return false
        #endif
    }

    var isOfficialICloudJournalPreparing: Bool {
        #if os(iOS)
        return !isFreeProvisioningBuild
            && !Self.usesUITestLocalJournalRoot
            && JournalStore.isAppICloudContainerRoot(store.rootURL)
            && isWaitingForInitialICloudEntries
            && entries.isEmpty
            && trashEntries.isEmpty
        #else
        return false
        #endif
    }

    /// True while the journal is still arriving (startup, iCloud attaching,
    /// or entries streaming in). An empty list then means "not here yet",
    /// never "no entries".
    var isLoadingJournal: Bool {
        #if UI_TEST_SUPPORT
        if Self.uiTestSimulatesICloudJournalLoading { return true }
        #endif
        // Every signal here ends on its own. The initial iCloud wait and the
        // container resolver can otherwise outlive a genuinely empty journal
        // or an unavailable container, which must not look like it is
        // loading forever.
        return isLoadingEntries
            || isInitialICloudEntryWaitActive
            || iCloudContainerResolutionTask != nil
            || (iCloudTextHydrationTotal > 0
                && iCloudTextHydrationSettledCount < iCloudTextHydrationTotal)
    }

    /// Pairs that no longer need work: shown, or given up on after bounded
    /// retries (unreadable or confirmed absent).
    private var iCloudTextHydrationSettledCount: Int {
        iCloudTextHydrationCompleted
            + iCloudTextHydrationUnreadable
            + iCloudTextHydrationMissing
    }

    /// The bounded part of the initial iCloud wait: its retry ladder. An
    /// empty journal publishes no inventory, so the wait itself never ends.
    private var isInitialICloudEntryWaitActive: Bool {
        #if os(iOS)
        return isWaitingForInitialICloudEntries
            && initialICloudEntryLoadTask != nil
        #else
        return false
        #endif
    }

    #if UI_TEST_SUPPORT
    nonisolated private static var uiTestSimulatesICloudJournalLoading: Bool {
        usesUITestLocalJournalRoot
            && ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_SIMULATE_ICLOUD_LOADING"
            ] == "1"
    }
    #endif

    /// "12 of 340" while entries stream in from iCloud, if known.
    var journalLoadingProgress: (completed: Int, total: Int)? {
        #if UI_TEST_SUPPORT
        if Self.uiTestSimulatesICloudJournalLoading { return (12, 340) }
        #endif
        guard iCloudTextHydrationTotal > 0,
              iCloudTextHydrationSettledCount < iCloudTextHydrationTotal
        else { return nil }
        return (iCloudTextHydrationSettledCount, iCloudTextHydrationTotal)
    }

    var isFreeProvisioningBuild: Bool {
        #if os(iOS)
        Bundle.main.bundleIdentifier?.hasSuffix("LocalJournalFree") == true
        #else
        false
        #endif
    }

    var shouldShowSetupPanel: Bool {
        #if os(iOS)
        // iPhone must stay journal-first: sync-folder and bookmark problems are
        // optional Settings concerns, not a full-screen blocker for writing.
        return false
        #else
        needsJournalFolderSetup || hasEntryLoadAccessIssue
        #endif
    }

    var hasEntryLoadAccessIssue: Bool {
        if entryLoadError != nil { return true }
        if case .failed = journalFolderHealth { return true }
        return false
    }

    var needsJournalFolderSetup: Bool {
        #if os(iOS)
        // The iPhone app must be usable immediately with its local Documents
        // store. The signed app prefers its Daypost iCloud container,
        // not a prerequisite for creating or editing today's entry.
        return false
        #else
        return false
        #endif
    }

    /// True on the Mac when the user picked a folder of their own instead of
    /// LocalJournal's iCloud container. LocalJournal does not sync such a
    /// folder, so nothing may claim it does.
    var usesCustomJournalFolder: Bool {
        #if os(macOS)
        return preferences.hasCustomJournalRoot
            && !JournalStore.isAppICloudContainerRoot(store.rootURL)
        #else
        return false
        #endif
    }

    var missingEntryMediaRefs: [MediaRef] {
        guard permissionState.canRead else { return [] }
        return selectedEntry.sidecar.pinnedMedia.filter { mediaLibrary.fetchAsset(for: $0) == nil && $0.externalPath == nil }
    }

    var selectedEntryMarkdownURL: URL {
        store.markdownURL(for: selectedEntry)
    }

    func markdownURL(for date: Date) -> URL {
        store.markdownURL(for: date)
    }

    func markdownURL(for entry: JournalEntry) -> URL {
        store.markdownURL(for: entry)
    }

    func markdownExists(for date: Date) -> Bool {
        FileManager.default.fileExists(atPath: markdownURL(for: date).path)
    }

    func markdownExists(for entry: JournalEntry) -> Bool {
        FileManager.default.fileExists(atPath: markdownURL(for: entry).path)
    }

    func markdownText(for date: Date) async -> String? {
        let targetDate = Calendar.current.startOfDay(for: date)
        return versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        })?.entry.exportMarkdown
    }

    func markdownText(for entry: JournalEntry) async -> String? {
        versionedState.entry(storageID: entry.id)?.entry.exportMarkdown
    }

    func markdownURL(for target: MountedEntryLifecycleTarget) -> URL? {
        guard let entry = mountedEntry(for: target) else { return nil }
        return store.markdownURL(for: entry)
    }

    func markdownExists(for target: MountedEntryLifecycleTarget) -> Bool {
        guard let url = markdownURL(for: target) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    func markdownText(for target: MountedEntryLifecycleTarget) async -> String? {
        mountedEntry(for: target)?.exportMarkdown
    }

    var selectedEntrySidecarURL: URL {
        store.sidecarURL(for: selectedEntry)
    }

    var selectedEntryFileSummary: String {
        selectedEntryMarkdownURL.path
    }

    var selectedEntryMarkdownExists: Bool {
        FileManager.default.fileExists(atPath: selectedEntryMarkdownURL.path)
    }

    var selectedEntryEditSummary: String {
        let updated = selectedEntry.sidecar.updatedAt.formatted(date: .abbreviated, time: .shortened)
        return "Last edited \(updated) on \(selectedEntry.sidecar.lastEditedDevice)"
    }

    var selectedEntryTextSummary: String {
        let hasTitle = !selectedEntry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasBody = !selectedEntry.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let fileState = selectedEntryMarkdownExists ? "Markdown file exists" : "Not written yet"
        return [
            hasTitle ? "Title saved" : "No title",
            hasBody ? "Body saved" : "No body text",
            fileState
        ].joined(separator: " • ")
    }

    var selectedEntryMediaSummary: String {
        let refs = selectedEntry.sidecar.mediaRefs
        let photoCount = refs.filter { $0.mediaType == .photo }.count
        let videoCount = refs.filter { $0.mediaType == .video }.count
        let externalCount = refs.filter { $0.externalPath != nil }.count
        let locatedCount = refs.filter(\.hasLocation).count
        let availability = MediaAvailabilitySummary(refs: refs)
        var parts = [
            "\(refs.count) refs",
            "\(photoCount) photos",
            "\(videoCount) videos",
            "\(selectedEntry.sidecar.hiddenMedia.count) removed",
            availability.compactLine
        ]
        if externalCount > 0 {
            parts.append("\(externalCount) external")
        }
        if locatedCount > 0 {
            parts.append("\(locatedCount) located")
        }
        return parts.joined(separator: " • ")
    }

    var selectedMediaAvailabilitySummary: String {
        MediaAvailabilitySummary(refs: selectedEntry.sidecar.mediaRefs).compactLine
    }

    var selectedMediaHydrationLine: String {
        let dateLabel = selectedDate.formatted(.dateTime.month(.abbreviated).day())
        return "\(dateLabel) • \(selectedMediaAvailabilitySummary)"
    }

    var starredEntryCount: Int {
        entries.filter(\.sidecar.isStarred).count
    }

    var trashEntryCount: Int {
        trashEntries.count + visibleFirstInstallDraftTrashEntries.count
    }

    var mediaRefreshSummary: String {
        if isLoadingDayMedia {
            return "Checking Photos..."
        }
        if !selectedEntry.sidecar.mediaRefs.isEmpty {
            return selectedMediaHydrationLine
        }
        if !permissionState.canRead {
            let count = selectedEntry.sidecar.mediaRefs.count
            if count > 0 {
                return "\(count) linked; Photos access \(permissionState.displayName.lowercased())"
            }
            return "Photos access \(permissionState.displayName.lowercased())"
        }
        if let lastMediaRefreshAt {
            return "Checked \(lastMediaRefreshAt.formatted(date: .omitted, time: .shortened))"
        }
        return "Not checked yet"
    }

    var olderSavedEntryDate: Date? {
        entries.map(\.date).filter { $0 < selectedDate }.max()
    }

    var newerSavedEntryDate: Date? {
        entries.map(\.date).filter { $0 > selectedDate }.min()
    }

    var latestSavedEntryDate: Date? {
        entries.first?.date
    }

    var savedEntryPositionSummary: String {
        if isShowingTrash {
            guard !trashEntries.isEmpty else {
                return "Trash is empty"
            }
            return "\(trashEntries.count) entries in Trash"
        }
        guard !entries.isEmpty else {
            return "No saved entries yet"
        }
        if let index = entries.firstIndex(where: { $0.id == selectedEntry.id }) {
            return "Saved entry \(index + 1) of \(entries.count)"
        }
        return "No saved entry for this date"
    }

    var entryFilterSummary: String {
        let count = filteredEntries.count
        guard count > 0 else {
            if let selectedTag {
                return "No #\(selectedTag) entries in \(journalBrowseMode.summaryLabel)"
            }
            return "No \(entryListFilter.summaryLabel) entries in \(journalBrowseMode.summaryLabel)"
        }
        if let selectedTag {
            return "Showing \(count) #\(selectedTag) entries"
        }
        if entryListFilter == .all && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Showing \(count) \(journalBrowseMode.summaryLabel) entries"
        }
        return "Showing \(count) \(entryListFilter.summaryLabel) entries in \(journalBrowseMode.summaryLabel)"
    }

    var diagnosticReport: String {
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        let selectedDateString = DateFormatting.dayString(from: selectedDate)
        let latestEntryString = latestSavedEntryDate.map { DateFormatting.dayString(from: $0) } ?? "none"
        let journalFolderState = "\(journalFolderHealth.title) - \(journalFolderHealth.detail)"
        let rootSnapshot = rootCoordinator.snapshot()
        let rootDescription = rootSnapshot.currentSession?.rootID.description ?? "closed"
        let repositoryRootBinding: String
        if let expectedRootID = journalRepositoryRootID {
            if let observedRootID = try? JournalRootID.descriptorAnchored(
                at: store.rootURL
            ) {
                repositoryRootBinding = observedRootID == expectedRootID
                    ? "current"
                    : "changed"
            } else {
                repositoryRootBinding = "unavailable"
            }
        } else {
            repositoryRootBinding = "not bound"
        }
        let productionAccessPhase = productionAccessSnapshot?.phase.diagnosticCode
            ?? "unavailable"
        let productionAccessBlockers = productionAccessSnapshot?.blockers
            .map(\.diagnosticCode)
            .joined(separator: ", ") ?? "unavailable"
        let draftRecoverySummary: String
        switch draftRecoveryHealth {
        case .unavailable:
            draftRecoverySummary = "unavailable"
        case .ready(let recordCount):
            draftRecoverySummary = "ready (\(recordCount) records)"
        case .failed(let message):
            draftRecoverySummary = "failed - \(message)"
        case .requiresRestart(let message):
            draftRecoverySummary = "restart required - \(message)"
        }
        let externalFolder = externalRootPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "not selected"
            : "selected"
        let externalBackupFolder = externalBackupPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty ? "not selected" : "selected"

        return [
            "LocalJournal Diagnostics",
            "Generated: \(clock.now().formatted(date: .abbreviated, time: .standard))",
            "Bundle: \(bundleID)",
            "Version: \(version) (\(build))",
            "Build mode: \(buildModeSummary)",
            "Storage: \(storageSummary)",
            "Journal files: \(syncSummary)",
            "Journal root: \(rootDescription)",
            "Journal root generation: \(rootSnapshot.rootGeneration)",
            "Repository root binding: \(repositoryRootBinding)",
            "Editing safety phase: \(productionAccessPhase)",
            "Editing safety blockers: \(productionAccessBlockers.isEmpty ? "none" : productionAccessBlockers)",
            "Mutation service: \(productionMutationServiceDiagnostic)",
            "Draft recovery: \(draftRecoverySummary)",
            "External backup folder: \(externalBackupFolder)",
            "Folder health: \(journalFolderState)",
            "Photos permission: \(permissionState.displayName)",
            "Photos request active: \(isRequestingPhotoPermission ? "yes" : "no")",
            "Selected date: \(selectedDateString)",
            "Selected markdown: \(selectedEntryMarkdownExists ? "available" : "not written")",
            "Selected text: \(selectedEntryTextSummary)",
            "Selected media: \(selectedEntryMediaSummary)",
            "Selected starred: \(selectedEntry.sidecar.isStarred ? "yes" : "no")",
            "Location surfaces: \(isLocationSurfacesEnabled ? "shown" : "hidden")",
            "Selected location: \(displayLocationTitle(for: selectedEntry) ?? (isLocationSurfacesEnabled ? "none" : "hidden by location privacy"))",
            "Media refresh: \(mediaRefreshSummary)",
            "Saved entries: \(entries.count)",
            "Starred entries: \(starredEntryCount)",
            "Custom templates: \(customTemplates.count)",
            "Named places: \(locationNames.count)",
            "Latest saved entry: \(latestEntryString)",
            "Browse mode: \(journalBrowseMode.title)",
            "Selected tag: \(selectedTag.map { "#\($0)" } ?? "none")",
            "Entry filter: \(entryListFilter.title) - \(entryFilterSummary)",
            "External media folder: \(externalFolder)",
            "External media scanning: \(isScanningExternalMedia ? "yes" : "no")",
            "Status: \(statusMessage)"
        ].joined(separator: "\n")
    }

    #if os(iOS)
    var startupStateDiagnosticReport: String {
        let configuredRoot = preferences.configuredJournalRoot()?.url
        return diagnosticReport + "\n" + [
            "Startup resolver mode: asynchronous",
            "Current direct iCloud URL: \(JournalStore.appICloudRootURL() == nil ? "unavailable" : "available")",
            "Current root kind: \(JournalStore.isAppICloudContainerRoot(store.rootURL) ? "iCloud" : (JournalStore.isLocalDocumentsRoot(store.rootURL) ? "local Documents" : "other"))",
            "Configured root kind: \(configuredRoot.map { JournalStore.isAppICloudContainerRoot($0) ? "iCloud" : "other" } ?? "none")",
            "Root session: \(rootCoordinator.snapshot().currentSession == nil ? "closed" : "open")",
            "Official iCloud unavailable: \(isOfficialICloudJournalUnavailable ? "yes" : "no")",
            "Entry load error: \(entryLoadError ?? "none")",
            "iCloud transition error: \(lastICloudRootTransitionError ?? "none")",
            "Active entries: \(entries.count)",
            "Trash entries: \(trashEntries.count)",
        ].joined(separator: "\n")
    }

    /// Content-free evidence for installed-device startup failures. Normal
    /// reads deliberately fail closed on canonical divergence, so this audit
    /// reports only logical coordinates and hashes from the authoritative
    /// branch graph; it never prints journal text or filesystem paths.
    func startupICloudBranchAuditDiagnosticReport() async -> String {
        guard let iCloudRoot = JournalStore.appICloudRootURL() else {
            return "iCloud branch audit: container unavailable"
        }
        do {
            let composition = try JournalRepositoryComposition.production(
                journalRootURL: iCloudRoot
            )
            let branches = try await composition
                .makeReadOnlyRepository()
                .branchSnapshot()
            var lines = [
                "iCloud branch events: \(branches.events.count)",
                "iCloud branch heads: \(branches.heads.count)",
                "iCloud branch conflicts: \(branches.conflicts.count)",
                "iCloud branch incomplete operations: \(branches.incompleteOperationIDs.count)",
                "iCloud branch projection receipts: \(branches.projectionReceipts.count)",
                "iCloud canonical divergences: \(branches.canonicalDivergences.count)",
            ]
            lines.append(contentsOf: branches.canonicalDivergences.enumerated().map {
                index, divergence in
                let hashPrefix = divergence.authoritativeEventHash.prefix(12)
                return [
                    "iCloud canonical divergence \(index + 1):",
                    divergence.locator.dateString,
                    divergence.locator.storageBasename,
                    divergence.artifact.rawValue,
                    divergence.expectation.rawValue,
                    divergence.kind.rawValue,
                    String(hashPrefix),
                ].joined(separator: " | ")
            })
            return lines.joined(separator: "\n")
        } catch {
            return "iCloud branch audit error: \(error.userSafeDescription)"
        }
    }

    func refreshSelectedICloudBaselineSidecarsForDiagnostic() async -> String {
        let environment = ProcessInfo.processInfo.environment
        guard environment[
            "LOCALJOURNAL_REFRESH_BASELINE_SIDECARS"
        ] == "1",
        let expectedRaw = environment[
            "LOCALJOURNAL_BASELINE_REFRESH_EXPECTED_COUNT"
        ],
        let expectedCount = Int(expectedRaw),
        expectedCount > 0,
        let hashesRaw = environment[
            "LOCALJOURNAL_BASELINE_REFRESH_EVENT_HASHES"
        ] else {
            return "iCloud baseline refresh: not requested"
        }
        guard let sidecarHashesRaw = environment[
            "LOCALJOURNAL_BASELINE_REFRESH_SIDECAR_SHA256S"
        ] else {
            return "iCloud baseline refresh: missing sidecar digests"
        }
        let selectedHashes = Set(hashesRaw.split(separator: ",").map(String.init))
        let sidecarHashes = Dictionary(
            uniqueKeysWithValues: sidecarHashesRaw.split(separator: ",").compactMap {
                item -> (String, String)? in
                let parts = item.split(separator: "=", maxSplits: 1).map(String.init)
                guard parts.count == 2 else { return nil }
                return (parts[0], parts[1])
            }
        )
        let isSHA256: (String) -> Bool = { hash in
            hash.count == 64 && hash.unicodeScalars.allSatisfy {
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
            }
        }
        guard selectedHashes.count == expectedCount,
              selectedHashes.allSatisfy(isSHA256),
              sidecarHashes.count == expectedCount,
              Set(sidecarHashes.keys) == selectedHashes,
              sidecarHashes.values.allSatisfy(isSHA256),
              let iCloudRoot = JournalStore.appICloudRootURL() else {
            return "iCloud baseline refresh: invalid selection"
        }

        do {
            let composition = try JournalRepositoryComposition.production(
                journalRootURL: iCloudRoot
            )
            let branches = try await composition
                .makeReadOnlyRepository()
                .branchSnapshot()
            let selectedHeads = branches.heads.filter {
                selectedHashes.contains($0.eventHash)
            }
            guard selectedHeads.count == expectedCount,
                  selectedHeads.allSatisfy({ head in
                    head.event.projection == nil
                        && branches.canonicalDivergences.contains(where: {
                            $0.authoritativeEventHash == head.eventHash
                                && $0.artifact == .sidecar
                                && $0.kind == .contentMismatch
                        })
                  }) else {
                return "iCloud baseline refresh: live audit did not match selection"
            }

            var expectedDigestByURL: [URL: String] = [:]
            for head in selectedHeads {
                guard case .snapshot(let content) = head.event.payload else {
                    return "iCloud baseline refresh: selected event was not a snapshot"
                }
                let parts = content.locator.dateString.split(separator: "-")
                let url = iCloudRoot
                    .appendingPathComponent("entries", isDirectory: true)
                    .appendingPathComponent(String(parts[0]), isDirectory: true)
                    .appendingPathComponent(String(parts[1]), isDirectory: true)
                    .appendingPathComponent(content.locator.storageBasename)
                    .appendingPathExtension("json")
                guard let expectedDigest = sidecarHashes[head.eventHash] else {
                    return "iCloud baseline refresh: selected digest was missing"
                }
                expectedDigestByURL[url] = expectedDigest
            }

            let fileManager = FileManager.default
            for url in expectedDigestByURL.keys {
                try fileManager.evictUbiquitousItem(at: url)
                try fileManager.startDownloadingUbiquitousItem(at: url)
            }
            func digest(_ url: URL) -> String? {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                    return nil
                }
                return SHA256.hash(data: data).map {
                    String(format: "%02x", $0)
                }.joined()
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(45))
            while ContinuousClock.now < deadline {
                let remaining = expectedDigestByURL.filter { url, expected in
                    digest(url) != expected
                }
                if remaining.isEmpty {
                    return "iCloud baseline refresh: refreshed \(expectedDigestByURL.count) of \(expectedDigestByURL.count)"
                }
                for url in remaining.keys {
                    try? fileManager.startDownloadingUbiquitousItem(at: url)
                }
                try await ContinuousClock().sleep(for: .milliseconds(500))
            }
            let refreshed = expectedDigestByURL.reduce(into: 0) { count, item in
                if digest(item.key) == item.value {
                    count += 1
                }
            }
            return "iCloud baseline refresh: refreshed \(refreshed) of \(expectedDigestByURL.count)"
        } catch {
            return "iCloud baseline refresh error: \(error.userSafeDescription)"
        }
    }
    #endif

    private static func monthTitle(for key: String) -> String {
        let parts = key.split(separator: "-")
        guard
            parts.count == 2,
            let year = Int(parts[0]),
            let month = Int(parts[1])
        else {
            return key
        }
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = 1
        let date = Calendar.current.date(from: components)
            ?? Date(timeIntervalSince1970: 0)
        return date.formatted(.dateTime.year().month(.wide))
    }

    private var locationNameByClusterKey: [String: String] {
        Dictionary(uniqueKeysWithValues: locationNames.map { ($0.clusterKey, $0.name) })
    }

    private var entryCandidatesForLocationSummaries: [JournalEntry] {
        var byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        if selectedEntry.hasUserVisibleContent {
            byID[selectedEntry.id] = selectedEntry
        }
        return Array(byID.values)
    }

    private func displayLocationTitle(forClusterKey key: String, fallback: String?) -> String? {
        guard isLocationSurfacesEnabled else { return nil }
        return namedLocationTitle(forClusterKey: key)
            ?? Self.readableLocationFallback(fallback)
    }

    private func namedLocationTitle(forClusterKey key: String) -> String? {
        guard let name = locationNameByClusterKey[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        return name
    }

    private nonisolated static func readableLocationFallback(_ fallback: String?) -> String? {
        guard let fallback = fallback?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty else {
            return nil
        }
        if looksLikeCoordinateLabel(fallback) {
            return "Location"
        }
        return fallback
    }

    private nonisolated static func looksLikeCoordinateLabel(_ value: String) -> Bool {
        let parts = value.split(separator: ",", maxSplits: 1).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard parts.count == 2 else { return false }
        return Double(parts[0]) != nil && Double(parts[1]) != nil
    }

    private static var appDeviceName: String {
        #if os(iOS)
        #if UI_TEST_SUPPORT
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_DEVICE_NAME_LOOKUP"
        ] == "1" {
            return "Isolated Test Device"
        }
        #endif
        let deviceName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !deviceName.isEmpty {
            return deviceName
        }
        #endif
        return DeviceIdentity.currentName
    }

    private static func applicationSupportBaseURL() throws -> URL {
        guard let url = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw JournalAppInstallIdentityError.unavailableApplicationSupport
        }
        return url
    }

    private static func firstInstallDraftStoreURL() -> URL {
        let defaultURL = JournalFirstInstallDraftStore.defaultURL()
        #if UI_TEST_SUPPORT
        let environment = ProcessInfo.processInfo.environment
        if let suffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let rawToken = environment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           let token = UUID(uuidString: rawToken),
           let isolatedDocuments = JournalStore.isolatedUITestDocumentsRootURL(
            environment: environment
           ),
           !suffix.isEmpty,
           suffix.unicodeScalars.allSatisfy({
               CharacterSet.alphanumerics.contains($0) || $0 == "-"
            }) {
            _ = isolatedDocuments
            let fixtureBaseURL = defaultURL
                .deletingLastPathComponent()
                .appendingPathComponent("UI Tests", isDirectory: true)
            return fixtureBaseURL
                .appendingPathComponent(suffix, isDirectory: true)
                .appendingPathComponent(token.uuidString.lowercased(), isDirectory: true)
                .appendingPathComponent("first-install-drafts-v1.json")
        }
        #endif
        return defaultURL
    }

    /// Product builds keep the production-writer recovery snapshot inside the
    /// app's own sandbox. This is deliberately separate from the iCloud journal
    /// namespace and requires no Powerbox prompt. A user-selected external
    /// destination is an optional extra backup, never an onboarding gate.
    private static func prepareAutomaticBackupRootURL() throws -> URL {
        let root = try applicationSupportBaseURL()
            .appendingPathComponent("LocalJournal", isDirectory: true)
            .appendingPathComponent("Automatic Backups", isDirectory: true)
            .standardizedFileURL
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return root
    }

    private static var currentAppBuild: Int {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return max(Int(raw ?? "") ?? 1, 1)
    }

    func start() async {
        guard !didStart else { return }
        didStart = true
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(.modelStart)
        await loadFirstInstallDraftsIfNeeded()
        let bootstrapSession = rootCoordinator.snapshot().currentSession
        let normalizationResult = await normalizeLegacyStoreRootIfNeeded()
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(.rootNormalized)
        if bootstrapRootScopeUnavailable,
           !normalizationResult,
           rootCoordinator.snapshot().currentSession == bootstrapSession {
            await closeJournalSession(reason: .permissionLost)
            entryLoadError = "Daypost no longer has permission to read the journal folder."
            journalFolderHealth = .failed(
                entryLoadError ?? "Journal folder needs access",
                clock.now()
            )
            statusMessage = "Journal folder needs access"
            return
        }
        let startupRootSnapshot = rootCoordinator.snapshot()
        traceStartup(
            "start rootID=\(startupRootSnapshot.currentSession?.rootID.description ?? "closed") "
                + "generation=\(startupRootSnapshot.rootGeneration) "
                + "isICloud=\(JournalStore.isAppICloudContainerRoot(store.rootURL))"
        )
        #if os(iOS)
        if !Self.usesUITestLocalJournalRoot {
            // Existing journal content must paint from app-local state before
            // any iCloud capability call. The live container is resolved and
            // verified in a model-owned background task; it never extends the
            // interactive startup critical path.
            let presentedStartupProjection = await loadImmediateStartupProjectionIfAvailable()
            if presentedStartupProjection {
                presentCachedICloudConnectingState()
                InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                    .startupJournalVisible
                )
            }
            scheduleICloudContainerAttachmentIfNeeded()
            if isOfficialICloudJournalUnavailable {
                if !presentedStartupProjection {
                    presentEmptyICloudConnectingState()
                }
                return
            }
            if JournalStore.isAppICloudContainerRoot(store.rootURL) {
                requestUbiquitousJournalMetadataDownloadInBackground()
            }
        }
        #endif
        await seedUITestMediaFilterEntriesIfNeeded()
        await seedUITestForegroundMediaOnlyEntryIfNeeded()
        await seedUITestOnThisDayEntryIfNeeded()
        await seedUITestTagOverflowEntriesIfNeeded()
        await seedUITestTimelineScrollEntriesIfNeeded()
        seedUITestTimelinePlaceholderIfNeeded()
        seedUITestOrphanedTimelineInventoryIfNeeded()
        await migrateLegacyVisibleICloudDriveJournalIfNeeded()
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(
            .startupPreflightComplete
        )
        // A successful normalization or iCloud root transition already loaded
        // and applied the authoritative snapshot. Reading it again adds a
        // second complete repository traversal on every first launch; later
        // iCloud materialization is handled by the bounded warm-up task.
        if !normalizationResult {
            await reloadAll()
        }
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(.entriesLoaded)
        if needsJournalFolderSetup {
            selectedEntry = JournalEntry(date: selectedDate)
            clearEntrySelection()
            dayMedia = []
            entryLoadError = "Choose a LocalJournal folder in Settings if you want to sync with another device."
            journalFolderHealth = .failed(
                entryLoadError ?? "Journal folder needs access",
                clock.now()
            )
            statusMessage = "Journal folder needs access"
        } else {
            #if os(iOS)
            if !JournalStore.isAppICloudContainerRoot(store.rootURL) || !entries.isEmpty || !trashEntries.isEmpty {
                // Keep journal selection independent of Photos consent. The
                // iOS root launches first-run authorization in a separate
                // post-first-frame task so it can never wait behind iCloud or
                // extend the journal startup critical path.
                await select(date: selectedDate, refreshMedia: false)
            } else {
                selectedEntry = JournalEntry(date: selectedDate)
                clearEntrySelection()
                dayMedia = []
            }
            #else
            await select(date: selectedDate)
            #endif
            verifyJournalFolder()
            InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                .initialSelectionReady
            )
            // Reading and navigation must become interactive as soon as the
            // journal snapshot is available. Registration, exact-generation
            // backup, and iCloud retry remain fail-closed for writes, but run
            // in a model-owned task so a slow provider cannot hold the launch
            // task (and the entire editor UI) for tens of seconds.
            scheduleProductionWritingPreparation()
            InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                .backgroundWorkScheduled
            )
        }
    }

    /// True for work running inside the automatic preparation pass. A root
    /// rebind started there must not cancel the pass it is part of: that
    /// forced the rebind itself to report "cancelled" and left writing off
    /// with no failure and no retry.
    @TaskLocal private static var isInsideProductionPreparationPass = false

    private func cancelProductionWritingPreparation() {
        if productionWritingPreparationGeneration < UInt64.max {
            productionWritingPreparationGeneration += 1
        }
        if !Self.isInsideProductionPreparationPass {
            productionWritingPreparationTask?.cancel()
            productionWritingPreparationTask = nil
        }
        productionWritingRetryTask?.cancel()
        productionWritingRetryTask = nil
    }

    private func cancelFirstInstallDraftPromotion() {
        firstInstallDraftPromotionTask?.cancel()
        firstInstallDraftPromotionTask = nil
        firstInstallDraftPromotionNeedsRerun = false
        firstInstallDraftPromotionRetryTask?.cancel()
        firstInstallDraftPromotionRetryTask = nil
        firstInstallDraftCloudReconciliationTask?.cancel()
        firstInstallDraftCloudReconciliationTask = nil
        if !isMountedFirstInstallDraftPromotionCommitting {
            mountedFirstInstallDraftPromotionTask?.cancel()
            mountedFirstInstallDraftPromotionTask = nil
            mountedFirstInstallDraftPromotionEntryID = nil
        }
        draftRecoveryCheckpointPromotionTask?.cancel()
        draftRecoveryCheckpointPromotionTask = nil
    }

    /// Drafts and paused-edit checkpoints wait for canonical writing. When it
    /// comes back (launch activation, a foreground writer refresh, a session
    /// swap), promote them in the background instead of waiting for the
    /// editor to be reopened or closed.
    private func scheduleWritingResumedPromotions() {
        attemptedDraftRecoveryCheckpointPromotions.removeAll()
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.canMutateJournal else { return }
            self.scheduleFirstInstallDraftPromotionIfNeeded()
            await self.applyQueuedMediaRemovals()
        }
    }

    private func scheduleProductionWritingPreparation(
        isAutomaticRetry: Bool = false
    ) {
        cancelProductionWritingPreparation()
        #if UI_TEST_SUPPORT
        // The macOS read-only product-state acceptance owns this explicit
        // fixture. Keep automatic zero-configuration preparation from racing
        // the test and making the attention notice disappear before it can be
        // exercised. Shipping targets never compile this environment hook.
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY"
        ] != "1" else { return }
        #endif
        guard productionAccessController != nil,
              let expectedSession = rootCoordinator.snapshot().currentSession
        else { return }
        let generation = productionWritingPreparationGeneration
        let passID = UUID()
        productionWritingPreparationPassID = passID
        productionWritingPreparationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            guard !Task.isCancelled,
                  self.productionWritingPreparationGeneration == generation,
                  self.rootCoordinator.snapshot().currentSession == expectedSession
            else { return }
            // Scheduling cancels the previous pass, which may still be
            // unwinding. Starting while it holds the updating flag would make
            // this pass a silent no-op, with no retry behind it.
            for _ in 0..<50 where self.isUpdatingProductionAccess {
                try? await self.scheduler.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
            }
            await Self.$isInsideProductionPreparationPass.withValue(true) {
                await self.ensureProductionWritingReady(
                    isAutomaticRetry: isAutomaticRetry
                )
            }
            guard self.productionWritingPreparationPassID == passID else { return }
            self.productionWritingPreparationTask = nil
        }
    }

    /// Nothing else restarts writing setup while the app stays in front: the
    /// retry chain is bounded and several exits leave no retry behind. When
    /// writing is off with no blocker that explains it, start a fresh pass,
    /// at most once a minute.
    /// A tap on a control that is waiting for writing is a request to try
    /// again now, not after the next watchdog tick.
    func retryWritingSetupFromUserAction() {
        guard !canMutateJournal,
              productionWritingPreparationTask == nil,
              !isUpdatingProductionAccess else { return }
        productionWritingWatchdogAt = clock.now()
        scheduleProductionWritingPreparation(isAutomaticRetry: false)
    }

    func nudgeProductionWritingPreparationIfStalled() {
        let now = clock.now()
        guard JournalWritingSetupRetryPolicy.watchdogShouldStartPass(
            JournalWritingSetupRetryPolicy.WatchdogInputs(
                canMutateJournal: canMutateJournal,
                isLoadingJournal: isLoadingJournal,
                isICloudJournalUnavailable: isOfficialICloudJournalUnavailable,
                hasProductionAccessController: productionAccessController != nil,
                isPreparationPassRunning: productionWritingPreparationTask != nil,
                isRetryScheduled: productionWritingRetryTask != nil,
                isUpdatingProductionAccess: isUpdatingProductionAccess,
                hasBlockers: !(productionAccessSnapshot?.blockers.isEmpty ?? true)
            ),
            lastStart: productionWritingWatchdogAt,
            now: now
        ) else { return }
        productionWritingWatchdogAt = now
        scheduleProductionWritingPreparation(isAutomaticRetry: true)
    }

    /// Re-runs automatic setup after a pass that left writing off. Only the
    /// 15 s re-arm for a narrow iCloud wait existed, so every other outcome
    /// (a backup still failing after its steps, a half-delivered entry,
    /// unverified history) stayed read-only until the user left the app or
    /// tapped Try Again. Such blockers often clear once iCloud delivers the
    /// rest, so they get a bounded number of re-checks; an iCloud wait keeps
    /// retrying at the slowest step. Launch, foreground and Try Again still
    /// start a fresh pass at any time.
    private func scheduleProductionWritingRetryIfStillBlocked() {
        productionWritingRetryTask?.cancel()
        productionWritingRetryTask = nil
        guard !canMutateJournal else {
            productionWritingRetryAttempt = 0
            return
        }
        // A writable inspection with no live writer is a build failure that
        // iCloud settling can fix, so it keeps retrying at the slowest step.
        guard let retry = JournalWritingSetupRetryPolicy.nextRetry(
                attempt: productionWritingRetryAttempt,
                isWaitingForICloud: isProductionAccessWaitingForICloud,
                isWriterBuildPending: productionAccessSnapshot?.isWritable == true
              ),
              productionAccessController != nil,
              let expectedSession = rootCoordinator.snapshot().currentSession
        else { return }
        productionWritingRetryAttempt = retry.nextAttempt
        let delay = retry.delaySeconds
        productionWritingRetryTask = Task { @MainActor [weak self] in
            try? await self?.scheduler.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self,
                  self.rootCoordinator.snapshot().currentSession == expectedSession,
                  !self.canMutateJournal else { return }
            self.productionWritingRetryTask = nil
            self.scheduleProductionWritingPreparation(isAutomaticRetry: true)
        }
    }

    func prepareForUserInitiatedWrite() async -> Bool {
        if canMutateJournal {
            // A retained production capability is not sufficient by itself:
            // the current process must also have constructed the live-fenced
            // mutation service. This guards app upgrades and iCloud root
            // rematerialization from presenting an enabled + button backed by
            // a stale in-memory writer state.
            if productionAccessController != nil,
               productionAccessSnapshot?.isWritable == true,
               productionMutationServiceDiagnostic != "ready" {
                await refreshProductionAccess(resumeDurableIntent: false)
                guard canMutateJournal,
                      productionMutationServiceDiagnostic == "ready" else {
                    return false
                }
            }
            if productionAccessSnapshot?.isWritable == true {
                journalFolderHealth = .writable(clock.now())
                if statusMessage.localizedCaseInsensitiveContains("syncing")
                    || statusMessage.localizedCaseInsensitiveContains("preparing")
                    || statusMessage.localizedCaseInsensitiveContains("disabled")
                    || statusMessage.localizedCaseInsensitiveContains("read-only") {
                    statusMessage = "Journal ready"
                }
            }
            return true
        }
        guard productionAccessController != nil else {
            statusMessage = repositoryWriterAvailability.unavailableReason
                ?? "Journal writing is unavailable."
            return false
        }
        statusMessage = "Preparing journal for writing…"
        if productionWritingPreparationTask == nil && !isUpdatingProductionAccess {
            scheduleProductionWritingPreparation()
        }
        // The UI presents an in-progress state while this bounded wait runs.
        // The underlying model-owned task continues safely if iCloud needs
        // longer, so a timeout never cancels recovery or loses user work.
        for _ in 0..<80 {
            if canMutateJournal { return true }
            // A File Provider rematerialization deliberately cancels the task
            // tied to the old descriptor-rooted session. Once that task has
            // unwound, immediately start preparation for the rebound session
            // instead of leaving Create Today inert until another launch.
            if productionWritingPreparationTask == nil,
               !isUpdatingProductionAccess {
                scheduleProductionWritingPreparation()
            }
            try? await scheduler.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return false }
        }
        if canMutateJournal { return true }
        statusMessage = productionAccessSnapshot?.phase == .conflictRemediation
            ? "Journal needs attention before a new entry can be created."
            : "Journal is still syncing. Try Create Today again in a moment."
        return false
    }

    private func seedUITestMediaFilterEntriesIfNeeded() async {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_MEDIA_FILTER"] == "1" else { return }
        let calendar = Calendar(identifier: .gregorian)
        let baseDate = calendar.date(
            from: DateComponents(year: 2026, month: 6, day: 22)
        ) ?? clock.now()
        let textDate = calendar.date(byAdding: .day, value: -1, to: baseDate) ?? baseDate
        let mediaRef = MediaRef(
            globalKey: "ui-test-main-media-filter-photo",
            creationDate: baseDate.addingTimeInterval(12 * 60 * 60),
            mediaType: .photo,
            filename: "ui-test-main-media-filter-photo.heic",
            pixelWidth: 3024,
            pixelHeight: 4032,
            availabilityStatus: .unavailable,
            availabilityDetail: "UI test media filter fixture"
        )
        var mediaRefs = [mediaRef]
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_MEDIA_PREVIEW_SEQUENCE"
        ] == "1" {
            mediaRefs.append(
                MediaRef(
                    globalKey: "ui-test-main-media-filter-photo-second",
                    creationDate: baseDate.addingTimeInterval(13 * 60 * 60),
                    mediaType: .photo,
                    filename: "ui-test-main-media-filter-photo-second.heic",
                    pixelWidth: 4032,
                    pixelHeight: 3024,
                    availabilityStatus: .unavailable,
                    availabilityDetail: "UI test media preview sequence fixture"
                )
            )
        }
        let seededMediaRefs = mediaRefs
        let mediaDateString = DateFormatting.dayString(from: baseDate)
        let textDateString = DateFormatting.dayString(from: textDate)
        let mediaEntryID = EntryID(
            rawValue: UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
        )
        let textEntryID = EntryID(
            rawValue: UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
        )
        if versionedState.entry(logicalID: mediaEntryID) == nil {
            _ = await performRepositoryMutation("Seeding UI test media entry") { service in
                await service.create(
                    entryID: mediaEntryID,
                    dateString: mediaDateString,
                    title: "Media filter visible",
                    body: "This entry has media refs and should appear in Days With Media.",
                    mediaRefs: seededMediaRefs
                )
            }
        }
        if versionedState.entry(logicalID: textEntryID) == nil {
            _ = await performRepositoryMutation("Seeding UI test text entry") { service in
                await service.create(
                    entryID: textEntryID,
                    dateString: textDateString,
                    title: "Media filter hidden text",
                    body: "This entry has no media refs and should not appear in Days With Media."
                )
            }
        }
        #else
        return
        #endif
    }

    private func seedUITestForegroundMediaOnlyEntryIfNeeded() async {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY"
        ] == "1",
              let uuid = UUID(
                uuidString: "10000000-0000-4000-8000-000000000006"
              ) else { return }

        let calendar = Calendar.current
        let entryDate = calendar.date(
            byAdding: .day,
            value: -2,
            to: calendar.startOfDay(for: clock.now())
        ) ?? clock.now().addingTimeInterval(-2 * 24 * 60 * 60)
        let entryID = EntryID(rawValue: uuid)
        guard versionedState.entry(logicalID: entryID) == nil else { return }
        let mediaRef = MediaRef(
            globalKey: "ui-test-foreground-media-only",
            creationDate: entryDate.addingTimeInterval(12 * 60 * 60),
            mediaType: .photo,
            filename: "ui-test-foreground-media-only.heic",
            pixelWidth: 1_320,
            pixelHeight: 2_868,
            availabilityStatus: .unavailable,
            availabilityDetail: "UI test foreground media-only fixture"
        )
        _ = await performRepositoryMutation(
            "Seeding UI test foreground media-only entry"
        ) { service in
            await service.create(
                entryID: entryID,
                dateString: DateFormatting.dayString(from: entryDate),
                title: "",
                body: "",
                mediaRefs: [mediaRef]
            )
        }
        #else
        return
        #endif
    }

    private func seedUITestOnThisDayEntryIfNeeded() async {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY"
        ] == "1",
              let uuid = UUID(
                uuidString: "10000000-0000-4000-8000-000000000003"
              )
        else { return }
        let calendar = Calendar.current
        let anchor = clock.now()
        let memoryDate = calendar.date(
            byAdding: .year,
            value: -1,
            to: anchor
        ) ?? anchor.addingTimeInterval(-365 * 24 * 60 * 60)
        let entryID = EntryID(rawValue: uuid)
        if versionedState.entry(logicalID: entryID) == nil {
            _ = await performRepositoryMutation("Seeding UI test memory entry") { service in
                await service.create(
                    entryID: entryID,
                    dateString: DateFormatting.dayString(from: memoryDate),
                    title: "Prior year menu memory",
                    body: "Opened from the header On This Day menu."
                )
            }
        }

        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY_DUPLICATE"
        ] == "1",
              let duplicateUUID = UUID(
                uuidString: "10000000-0000-4000-8000-000000000004"
              ) else { return }
        let duplicateID = EntryID(rawValue: duplicateUUID)
        if versionedState.entry(logicalID: duplicateID) == nil {
            _ = await performRepositoryMutation(
                "Seeding duplicate-day UI test memory entry"
            ) { service in
                await service.create(
                    entryID: duplicateID,
                    dateString: DateFormatting.dayString(from: memoryDate),
                    title: "Prior year menu memory second",
                    body: "Opened the exact second same-day memory from Entry Tools."
                )
            }
        }
        #else
        return
        #endif
    }

    private func seedUITestTagOverflowEntriesIfNeeded() async {
        #if UI_TEST_SUPPORT
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW"
        ] == "1",
              Self.isIsolatedUITestJournalRoot(store.rootURL),
              let taggedUUID = UUID(
                uuidString: "10000000-0000-4000-8000-000000000004"
              ),
              let untaggedUUID = UUID(
                uuidString: "10000000-0000-4000-8000-000000000005"
              )
        else { return }

        let calendar = Calendar(identifier: .gregorian)
        let taggedDate = calendar.date(
            from: DateComponents(year: 2026, month: 6, day: 20)
        ) ?? clock.now()
        let untaggedDate = calendar.date(
            byAdding: .day,
            value: -1,
            to: taggedDate
        ) ?? taggedDate
        let overflowTags = (2...13).map {
            String(format: "#tag%02d", $0)
        }
        let taggedBody = (["Canonical #aurora menu fixture."] + overflowTags)
            .joined(separator: " ")

        if versionedState.entry(logicalID: EntryID(rawValue: taggedUUID)) == nil {
            _ = await performRepositoryMutation("Seeding UI test tagged entry") { service in
                await service.create(
                    entryID: EntryID(rawValue: taggedUUID),
                    dateString: DateFormatting.dayString(from: taggedDate),
                    title: "Tagged aurora menu fixture",
                    body: taggedBody
                )
            }
        }
        if versionedState.entry(logicalID: EntryID(rawValue: untaggedUUID)) == nil {
            _ = await performRepositoryMutation("Seeding UI test untagged entry") { service in
                await service.create(
                    entryID: EntryID(rawValue: untaggedUUID),
                    dateString: DateFormatting.dayString(from: untaggedDate),
                    title: "Untagged menu fixture",
                    body: "This canonical entry has no hashtags."
                )
            }
        }
        #else
        return
        #endif
    }

    private func seedUITestTimelineScrollEntriesIfNeeded() async {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL"
        ] == "1" else { return }
        let calendar = Calendar(identifier: .gregorian)
        let baseDate = calendar.date(
            from: DateComponents(year: 2026, month: 7, day: 17)
        ) ?? clock.now()
        for index in 0..<18 {
            let rawID = String(
                format: "20000000-0000-4000-8000-%012d",
                index + 1
            )
            guard let uuid = UUID(uuidString: rawID) else { continue }
            let entryID = EntryID(rawValue: uuid)
            guard versionedState.entry(logicalID: entryID) == nil else {
                continue
            }
            let date = calendar.date(
                byAdding: .day,
                value: -index,
                to: baseDate
            ) ?? baseDate
            _ = await performRepositoryMutation(
                "Seeding UI test scroll entry"
            ) { service in
                await service.create(
                    entryID: entryID,
                    dateString: DateFormatting.dayString(from: date),
                    title: String(format: "Scroll fixture %02d", index + 1),
                    body: "Vertical scrolling must win over the row swipe gesture."
                )
            }
        }
        #else
        return
        #endif
    }

    private func seedUITestTimelinePlaceholderIfNeeded() {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_TIMELINE_PLACEHOLDER"
        ] == "1",
              let rawID = UUID(
                uuidString: "30000000-0000-4000-8000-000000000001"
              ),
              let locator = try? StorageLocator.current(
                entryID: EntryID(rawValue: rawID),
                dateString: "2026-07-18"
              )
        else { return }
        applyICloudEntryInventory(
            ICloudEntryInventorySnapshot(
                activeStorageIDs: [locator.storageBasename],
                trashedStorageIDs: []
            )
        )
        #else
        return
        #endif
    }

    private func seedUITestOrphanedTimelineInventoryIfNeeded() {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY"
        ] == "1",
              let expectedSession = rootCoordinator.snapshot().currentSession,
              rootCoordinator.isCurrent(expectedSession),
              let expectedRepositoryRootID = journalRepositoryRootID,
              let rawID = UUID(
                uuidString: "30000000-0000-4000-8000-000000000002"
              ),
              let locator = try? StorageLocator.current(
                entryID: EntryID(rawValue: rawID),
                dateString: "2026-07-08"
              )
        else { return }
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY_MANUAL_RELEASE"
        ] == "1" {
            return
        }
        resetUITestOrphanedTimelineInventoryState()
        uiTestOrphanedTimelineInventorySession = expectedSession
        uiTestOrphanedTimelineInventoryRepositoryRootID = expectedRepositoryRootID
        applyICloudEntryInventory(
            ICloudEntryInventorySnapshot(
                activeStorageIDs: [locator.storageBasename],
                trashedStorageIDs: []
            )
        )
        let scheduler = self.scheduler
        uiTestOrphanedTimelineInventoryTask = Task { @MainActor [weak self] in
            // Leave the inventory promise visible long enough for UI tests to
            // prove the transition, then deliver a valid empty catalog whose
            // omission marks that basename as a stale index-only tombstone.
            try? await scheduler.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard self.uiTestOrphanedTimelineInventorySession == expectedSession,
                  self.rootCoordinator.isCurrent(expectedSession),
                  self.uiTestOrphanedTimelineInventoryRepositoryRootID == expectedRepositoryRootID,
                  self.journalRepositoryRootID == expectedRepositoryRootID,
                  Self.isIsolatedUITestJournalRoot(self.store.rootURL)
            else { return }
            self.resetUITestOrphanedTimelineInventoryState()
            self.applyTimelineCatalog(
                JournalTimelineCatalog(
                    generatedAt: self.clock.now(),
                    active: [],
                    trash: []
                )
            )
        }
        #else
        return
        #endif
    }

    func reloadAll() async {
        #if os(iOS)
        guard !isOfficialICloudJournalUnavailable else {
            await markICloudJournalUnavailable()
            return
        }
        if !isFreeProvisioningBuild,
           !Self.usesUITestLocalJournalRoot,
           JournalStore.isAppICloudContainerRoot(store.rootURL),
           let session = rootCoordinator.snapshot().currentSession {
            // The iPhone receive path is incremental by design. A repository
            // snapshot serializes the complete branch graph and every entry,
            // which stalls first paint and can replace a newer streamed row
            // with a stale File Provider view. Refresh only metadata here.
            statusMessage = "Syncing journal from iCloud..."
            if iCloudEntryHydrationCoordinator == nil {
                startICloudEntryStreamingIfNeeded(session: session)
            }
            requestUbiquitousJournalMetadataDownloadInBackground()
            iCloudEntryHydrationCoordinator?.rescan()
            isLoadingEntries = false
            if entries.isEmpty && trashEntries.isEmpty {
                startInitialICloudEntryLoadIfNeeded(reason: "incremental reload")
            }
            return
        }
        #endif
        guard !needsJournalFolderSetup else {
            await closeJournalSession(reason: .permissionLost)
            entryLoadError = "Choose a LocalJournal folder in Settings if you want to sync with another device."
            statusMessage = "Journal folder needs access"
            return
        }
        statusMessage = "Loading entries..."
        _ = await reloadEntries(reason: "reloadAll", purpose: .reload)
    }

    /// The Mac has no streaming iCloud receiver, so other devices' entries
    /// used to appear only after a relaunch, and editing one in between made
    /// a conflict copy. A cheap stamp comparison of the entry files runs on
    /// activation and on every safety tick; only a real change pays for a
    /// full reload. Never runs while the editor holds unsaved text.
    func reloadEntriesIfChangedOnOtherDevices() async {
        #if os(macOS)
        guard rootCoordinator.snapshot().currentSession != nil,
              repositorySession != nil,
              !isLoadingJournal,
              !hasUnsavedEditorDraft
        else { return }
        let store = store
        let stamps = await Task.detached(priority: .utility) {
            store.entryTreeStamps()
        }.value
        guard let stamps,
              store.rootURL == self.store.rootURL,
              stamps != macAppliedEntryTreeStamps,
              !isLoadingJournal,
              !hasUnsavedEditorDraft
        else { return }
        traceStartup("entry files changed on another device; reloading")
        _ = await reloadEntries(reason: "changed on another device", purpose: .reload)
        #endif
    }

    /// Checks shortly after the Mac app comes to the front, once a burst of
    /// activations has settled.
    func scheduleExternalEntryChangeCheck() {
        #if os(macOS)
        macExternalChangeCheckTask?.cancel()
        let scheduler = scheduler
        macExternalChangeCheckTask = Task { @MainActor [weak self] in
            try? await scheduler.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.reloadEntriesIfChangedOnOtherDevices()
        }
        #endif
    }

    private func reloadEntriesInBackground(
        reason: String,
        purpose: JournalRootLoadPurpose = .reload
    ) {
        Task { [weak self] in
            guard let self else { return }
            _ = await self.reloadEntries(reason: reason, purpose: purpose)
        }
    }

    @discardableResult
    private func reloadEntriesBounded(
        reason: String,
        purpose: JournalRootLoadPurpose,
        timeout: Duration
    ) async -> JournalRootReloadOutcome? {
        let reloadTask = Task { @MainActor in
            await reloadEntries(reason: reason, purpose: purpose)
        }
        let scheduler = scheduler
        return await withCheckedContinuation { continuation in
            let box = TimeoutContinuationBox(continuation)
            Task {
                box.resume(returning: await reloadTask.value)
            }
            Task.detached(priority: .utility) {
                do {
                    try await scheduler.sleep(for: timeout)
                } catch {
                    return
                }
                reloadTask.cancel()
                box.resume(returning: nil)
            }
        }
    }

    private func reloadEntries(
        reason: String,
        purpose: JournalRootLoadPurpose
    ) async -> JournalRootReloadOutcome {
        let store = store
        guard let repositorySession else {
            isLoadingEntries = false
            entryLoadError = "The journal repository is unavailable."
            statusMessage = "Journal folder needs access"
            return .noCurrentSession
        }
        let repository = repositorySession.repository
        let expectedRepositorySessionID = repositorySession.id
        let cache = searchCache
        let startedAt = clock.now()
        let scheduler = scheduler
        let errorBox = JournalRootLoadErrorBox()
        #if os(macOS)
        let entryTreeStampsBox = JournalEntryTreeStampsBox()
        let storeRootURL = store.rootURL
        #endif
        invalidateSearchProjection()
        if entryLoadPresentationGeneration < UInt64.max {
            entryLoadPresentationGeneration += 1
        }
        let presentationGeneration = entryLoadPresentationGeneration
        isLoadingEntries = true
        entryLoadError = nil

        Task { [weak self] in
            try? await scheduler.sleep(nanoseconds: 30_000_000_000)
            guard let self,
                  self.entryLoadPresentationGeneration == presentationGeneration,
                  self.isLoadingEntries,
                  self.entries.isEmpty
            else { return }
            let isICloudRoot = JournalStore.isAppICloudContainerRoot(self.store.rootURL)
            let message = isICloudRoot
                ? "iCloud Drive is still preparing Daypost files."
                : "Journal files are taking longer than expected to load. You can retry or choose a folder in Settings."
            self.traceStartup("entry load slow reason=\(reason) isICloud=\(isICloudRoot)")
            if isICloudRoot {
                self.entryLoadError = nil
                self.journalFolderHealth = .checking
                self.statusMessage = "Syncing journal from iCloud..."
                self.startInitialICloudEntryLoadIfNeeded(reason: "slow \(reason)")
            } else {
                self.entryLoadError = message
                self.journalFolderHealth = .failed(message, startedAt)
                self.statusMessage = "Journal folder needs access"
            }
        }

        var appliedState: VersionedJournalState?
        let selectedLogicalIDBeforeReload = versionedState.logicalID(
            storageID: selectedEntry.id
        )
        let selectionGenerationBeforeReload = selectionGeneration
        let outcome = await rootCoordinator.reloadSnapshot(
            purpose: purpose,
            load: { _ in
                do {
                    let delay = Self.uiTestEntryLoadDelaySeconds
                    if delay > 0 {
                        try await scheduler.sleep(
                            nanoseconds: UInt64(delay * 1_000_000_000)
                        )
                    }
                    #if os(macOS)
                    // Stamped before the read: a change that lands during
                    // it still differs, so the next check reloads again.
                    entryTreeStampsBox.record(
                        await Task.detached(priority: .utility) {
                            JournalStore.entryTreeStamps(rootURL: storeRootURL)
                        }.value
                    )
                    #endif
                    return VersionedJournalState(snapshot: try await repository.snapshot())
                } catch {
                    errorBox.record(error)
                    throw error
                }
            },
            apply: { loadedState, _ in
                guard self.repositorySession?.id
                        == expectedRepositorySessionID else { return }
                let logicalIDToPreserve = self.selectionGeneration
                    == selectionGenerationBeforeReload
                        ? selectedLogicalIDBeforeReload
                        : self.versionedState.logicalID(
                            storageID: self.selectedEntry.id
                        )
                self.versionedState = loadedState
                // Every row now comes from this root's own files.
                self.unverifiedRetainedStartupStorageIDs = []
                self.applyReloadedCollections(
                    EntryCollections(
                        active: loadedState.activeEntries,
                        trash: loadedState.trashEntries
                    ),
                    preservingSelectedLogicalID: logicalIDToPreserve
                )
                appliedState = loadedState
            }
        )

        switch outcome {
        case .committed(let session):
            guard let appliedState else { return outcome }
            #if os(macOS)
            macAppliedEntryTreeStamps = entryTreeStampsBox.stamps
            #endif
            InstalledLaunchPerformanceProbe.shared
                .markFirstCanonicalPairVerified(
                    verifiedCount: appliedState.active.count
                        + appliedState.trash.count
                )
            isShowingCachedStartupSnapshot = false
            isShowingLegacyStartupProjection = false
            let appliedCollections = EntryCollections(
                active: appliedState.activeEntries,
                trash: appliedState.trashEntries
            )
            traceStartup(
                "entry load success active=\(appliedCollections.active.count) "
                    + "trash=\(appliedCollections.trash.count) reason=\(reason)"
            )
            persistStartupSnapshotIfEligible(
                state: appliedState,
                session: session
            )
            loadStartupAccessoriesInBackground(from: store, session: session)
            scheduleInitialTimelineMediaIndex(for: appliedCollections.active)
            Task { [weak self] in
                guard let self, self.rootCoordinator.isCurrent(session) else { return }
                guard let owner = self.currentSearchCacheOwner else {
                    self.searchCacheRootID = nil
                    return
                }
                do {
                    try await self.runSearchCacheMutation(
                        "Rebuilding search index",
                        pendingAfterSeconds: 5
                    ) {
                        try cache?.rebuild(from: appliedCollections.active, owner: owner)
                    }
                    guard self.rootCoordinator.isCurrent(session),
                          self.journalRepositoryRootID == session.rootID else { return }
                    self.searchCacheRootID = session.rootID
                    self.scheduleSearchQueryIfNeeded(debounce: false)
                } catch {
                    guard self.rootCoordinator.isCurrent(session) else { return }
                    self.searchCacheRootID = nil
                }
            }
            if shouldWaitForInitialICloudEntries(appliedCollections) {
                startInitialICloudEntryLoadIfNeeded(reason: reason)
            } else {
                stopInitialICloudEntryLoad()
                statusMessage = appliedState.issues.isEmpty
                    ? "Loaded \(appliedCollections.active.count) entries"
                    : "Loaded \(appliedCollections.active.count) entries with \(appliedState.issues.count) file issues"
            }

        case .failed:
            guard entryLoadPresentationGeneration == presentationGeneration else { return outcome }
            isLoadingEntries = false
            let message = errorBox.message ?? "The journal folder could not be read."
            entryLoadError = message
            journalFolderHealth = .failed(message, clock.now())
            statusMessage = message
            traceStartup("entry load failure reason=\(reason) error=\(message)")
            if let closeReason = errorBox.closeReason {
                await closeJournalSession(reason: closeReason)
            }

        case .noCurrentSession:
            guard entryLoadPresentationGeneration == presentationGeneration else { return outcome }
            isLoadingEntries = false
            entryLoadError = "The journal folder is unavailable."
            statusMessage = "Journal folder needs access"

        case .stale, .cancelled, .invalidated:
            if entryLoadPresentationGeneration == presentationGeneration,
               rootCoordinator.snapshot().activeLoadPurpose == nil {
                isLoadingEntries = false
            }
        }
        return outcome
    }

    private func loadStartupAccessoriesInBackground(
        from store: JournalStore,
        session: JournalRootSessionIdentity
    ) {
        Task { [weak self] in
            guard let self else { return }
            do {
                let loadedTemplates = try await runStoreIO("Loading templates", timeoutSeconds: 3) {
                    try store.loadTemplates()
                }
                guard rootCoordinator.isCurrent(session) else { return }
                customTemplates = loadedTemplates
            } catch {
                guard rootCoordinator.isCurrent(session) else { return }
                customTemplates = []
                // A slow iCloud file must not leave the list empty for the
                // whole session: read it again without the launch timeout.
                Task { await self.reloadICloudRootFile(.templates) }
            }

            if rootCoordinator.isCurrent(session) {
                journalLibraryModifiedAt = nil
                let loadedLibrary = try? await runStoreIO("Loading journals", timeoutSeconds: 3) {
                    try store.loadJournalLibrary()
                }
                journalLibrary = loadedLibrary ?? .empty
                applyPendingJournalAssignments()
                journalScope = journalLibrary.validated(journalScope)
                if loadedLibrary == nil {
                    // Keep the late result instead of waiting for the next
                    // monitor pass.
                    Task { await self.reloadJournalLibraryIfChanged() }
                }
            }

            do {
                let loadedNames = try await runStoreIO("Loading location names", timeoutSeconds: 3) {
                    try store.loadLocationNames()
                }
                guard rootCoordinator.isCurrent(session) else { return }
                locationNames = loadedNames
            } catch {
                guard rootCoordinator.isCurrent(session) else { return }
                locationNames = []
                Task { await self.reloadICloudRootFile(.locationNames) }
            }

            // Branch/conflict diagnostics are correctness maintenance, not
            // first-screen content. Give launch, first thumbnails, and an
            // immediate user scroll a quiet window before starting full-tree
            // scans; cancellation above prevents stale-root work.
            try? await scheduler.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled,
                  rootCoordinator.isCurrent(session)
            else { return }
            await refreshAuthoritativeBranchSnapshot()
            await refreshConflictInbox()
        }
    }

    private func shouldWaitForInitialICloudEntries(_ collections: EntryCollections) -> Bool {
        #if os(iOS)
        return !isFreeProvisioningBuild
            && JournalStore.isAppICloudContainerRoot(store.rootURL)
            && collections.active.isEmpty
            && collections.trash.isEmpty
        #else
        return false
        #endif
    }

    private func startInitialICloudEntryLoadIfNeeded(reason: String) {
        #if os(iOS)
        guard !isFreeProvisioningBuild,
              JournalStore.isAppICloudContainerRoot(store.rootURL),
              entries.isEmpty,
              trashEntries.isEmpty
        else {
            stopInitialICloudEntryLoad()
            return
        }

        isWaitingForInitialICloudEntries = true
        entryLoadError = nil
        journalFolderHealth = .checking
        statusMessage = "Syncing journal from iCloud..."
        traceStartup("initial iCloud wait started reason=\(reason)")

        guard initialICloudEntryLoadTask == nil else { return }
        let scheduler = scheduler
        initialICloudEntryLoadTask = Task { [weak self] in
            let delays: [UInt64] = [2, 3, 5, 8, 13, 21, 30]
            for (index, delay) in delays.enumerated() {
                try? await scheduler.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self,
                          self.isWaitingForInitialICloudEntries,
                          self.entries.isEmpty,
                          self.trashEntries.isEmpty,
                          JournalStore.isAppICloudContainerRoot(self.store.rootURL)
                    else { return }
                    self.statusMessage = "Syncing journal from iCloud... \(index + 1)"
                    self.requestUbiquitousJournalMetadataDownloadInBackground()
                    self.iCloudEntryHydrationCoordinator?.rescan()
                }
            }

            await MainActor.run {
                guard let self,
                      self.isWaitingForInitialICloudEntries,
                      self.entries.isEmpty,
                      self.trashEntries.isEmpty
                else { return }
                // The absence of a materialized index is not evidence that the
                // account has no entries. Keep the streaming receiver alive and
                // avoid replacing it with a misleading empty-journal result.
                self.initialICloudEntryLoadTask = nil
                self.statusMessage = "iCloud is still preparing journal metadata"
            }
        }
        #endif
    }

    private func requestUbiquitousJournalMetadataDownloadInBackground() {
        let rootURL = store.rootURL
        let deviceName = Self.appDeviceName
        Task.detached(priority: .utility) {
            JournalStore(rootURL: rootURL, deviceName: deviceName)
                .requestUbiquitousJournalMetadataDownload()
        }
    }

    private func stopInitialICloudEntryLoad() {
        #if os(iOS)
        isWaitingForInitialICloudEntries = false
        initialICloudEntryLoadTask?.cancel()
        initialICloudEntryLoadTask = nil
        #endif
    }

    private func startICloudEntryStreamingIfNeeded(
        session: JournalRootSessionIdentity
    ) {
        #if os(iOS)
        guard !isFreeProvisioningBuild,
              !Self.usesUITestLocalJournalRoot,
              rootCoordinator.isCurrent(session),
              let repositoryScope = repositorySession?.id.readScope,
              JournalStore.isAppICloudContainerRoot(store.rootURL)
        else { return }
        iCloudEntryHydrationCoordinator?.stop()
        let expectedRootURL = store.rootURL.standardizedFileURL
        let coordinator = ICloudEntryHydrationCoordinator(
            rootURL: expectedRootURL,
            maximumConcurrentReads: 8
        )
        iCloudEntryHydrationCoordinator = coordinator
        coordinator.setInteractionActive(isEditorInteractionActive)
        coordinator.setSuspended(isICloudWatchingSuspended)
        coordinator.start { [weak self] event in
            // Taken as the coordinator emits, before the hop below: a save
            // applied in between must win over a re-read of older files.
            let localCommitSequence = self?.localRepositoryCommitSequence ?? 0
            Task { [weak self] in
                await self?.handleICloudEntryHydrationEvent(
                    event,
                    expectedSession: session,
                    expectedRepositoryScope: repositoryScope,
                    expectedRootURL: expectedRootURL,
                    localCommitSequenceAtEmit: localCommitSequence
                )
            }
        }
        coordinator.admit(storageIDs: unverifiedRetainedStartupStorageIDs)
        #endif
    }

    private func handleICloudEntryHydrationEvent(
        _ event: ICloudEntryHydrationEvent,
        expectedSession: JournalRootSessionIdentity,
        expectedRepositoryScope: JournalRepositoryReadScope,
        expectedRootURL: URL,
        localCommitSequenceAtEmit: UInt64
    ) async {
        // Fence on the journal being read, not the repository instance:
        // writer activation and every foreground access refresh replace the
        // repository session for the same root, and the receive stream must
        // keep delivering across those swaps.
        guard rootCoordinator.isCurrent(expectedSession),
              repositorySession?.id.readScope == expectedRepositoryScope,
              store.rootURL.standardizedFileURL == expectedRootURL
        else {
            droppedICloudEntryHydrationEventCount &+= 1
            traceStartup(
                "iCloud hydration event dropped count=\(droppedICloudEntryHydrationEventCount)"
            )
            return
        }
        switch event {
        case .catalog(let catalog):
            applyTimelineCatalog(catalog)

        case .inventory(let inventory):
            applyICloudEntryInventory(inventory)
            scheduleFirstInstallDraftPromotionIfNeeded()

        case .entries(let hydratedEntries):
            let storageIDs = Set(
                hydratedEntries.map(\.locator.storageBasename)
            )
            InstalledLaunchPerformanceProbe.shared
                .markFirstCanonicalPairVerified(
                    verifiedCount: hydratedEntries.count
                )
            // Re-reads of pairs whose bytes did not change are common (this
            // device's own saves, metadata-only changes). Skip those so the
            // timeline is not re-projected for nothing.
            let changedEntries = hydratedEntries.filter { entry in
                let storageID = entry.locator.storageBasename
                guard iCloudVerifiedStorageIDs.contains(storageID),
                      !timelineCatalogPendingStorageIDs.contains(storageID)
                else { return true }
                // This device saved the entry after these files were read;
                // the save's own file change brings a fresh re-read.
                if (localCommitSequenceByStorageID[storageID] ?? 0)
                    > localCommitSequenceAtEmit {
                    return false
                }
                return versionedState.entry(logicalID: entry.id) != entry
            }
            iCloudVerifiedStorageIDs.formUnion(storageIDs)
            scheduleInitialJournalSafetyScanIfNeeded()
            let selectedLogicalID = versionedState.logicalID(
                storageID: selectedEntry.id
            )
            let refreshedSelection = selectedLogicalID.map { logicalID in
                changedEntries.contains { $0.id == logicalID }
            } ?? false
            // Never swap the text under an unsaved edit. Its save carries the
            // older revision and comes back as a conflict that keeps the draft.
            let preservedDraftID = hasUnsavedEditorDraft
                ? selectedLogicalID
                : nil
            if !changedEntries.isEmpty {
                _ = await applyRepositoryChanges(
                    JournalMutationChangeSet(upserts: changedEntries),
                    preservingSelectedDraftFor: preservedDraftID,
                    isICloudReceive: true
                )
            }
            if refreshedSelection, preservedDraftID == nil {
                selectedEntryExternalRefreshGeneration &+= 1
            }
            if !hydratedEntries.isEmpty, isWaitingForInitialICloudEntries {
                stopInitialICloudEntryLoad()
            }
            scheduleFirstInstallDraftPromotionIfNeeded()

        case .removed(let storageIDs):
            await applyICloudEntryRemovals(storageIDs)

        case .rootFileChanged(let file):
            await reloadICloudRootFile(file)

        case .progress(let progress):
            let completed = progress.completed
            let total = progress.total
            iCloudTextHydrationCompleted = completed
            iCloudTextHydrationTotal = total
            iCloudTextHydrationUnreadable = progress.unreadable
            iCloudTextHydrationMissing = progress.missingStorageIDs.count
            if progress.missingStorageIDs != iCloudMissingStorageIDs {
                await applyICloudMissingStorageIDs(progress.missingStorageIDs)
            }
            if total > 0, initialICloudEntryLoadTask != nil {
                // The streaming coordinator now has exact legacy-index or
                // catalog locators. Do not let the old whole-snapshot fallback
                // start two seconds later and serialize all entries behind one
                // repository traversal.
                initialICloudEntryLoadTask?.cancel()
                initialICloudEntryLoadTask = nil
                traceStartup(
                    "iCloud streaming inventory ready total=\(total)"
                )
            }
            // Pairs given up on after bounded retries count as done here, so
            // one stuck or deleted pair cannot keep the journal loading.
            guard !progress.isSettled else {
                statusMessage = progress.unreadable == 0
                    ? "Journal text is up to date"
                    : "\(progress.unreadable) entries waiting for iCloud"
                // The streaming state is already the authenticated receive
                // projection. A whole-snapshot replacement here can observe a
                // stale File Provider index and hide a newly-created entry.
                finishStreamingHydration(session: expectedSession)
                return
            }
            statusMessage = "Syncing journal text \(completed) of \(total)"

        case .offlineDraftsChanged:
            scheduleFirstInstallDraftCloudReconciliation(rerunsIfBusy: false)
        }
    }

    /// Shown entries whose files were removed from this root by another
    /// device (permanently deleted there). The coordinator confirmed the
    /// removal on disk; this only updates what is on screen.
    private func applyICloudEntryRemovals(_ storageIDs: Set<String>) async {
        iCloudVerifiedStorageIDs.subtract(storageIDs)
        iCloudMissingStorageIDs.formUnion(storageIDs)
        let selectedLogicalID = versionedState.logicalID(
            storageID: selectedEntry.id
        )
        let deletions = storageIDs.compactMap { storageID -> EntryID? in
            guard let logicalID = versionedState.logicalID(
                storageID: storageID
            ) else { return nil }
            // Never pull an entry out from under an unsaved edit; its save
            // reports the missing file and the draft is kept.
            if hasUnsavedEditorDraft, logicalID == selectedLogicalID {
                return nil
            }
            return logicalID
        }
        timelineCatalogPendingStorageIDs.subtract(storageIDs)
        if deletions.isEmpty {
            applyReloadedCollections(
                EntryCollections(
                    active: versionedState.activeEntries,
                    trash: versionedState.trashEntries
                ),
                verifiedCanonical: false
            )
        } else {
            _ = await applyRepositoryChanges(
                JournalMutationChangeSet(deletions: deletions),
                isICloudReceive: true
            )
        }
    }

    /// Listed pairs confirmed absent from this root. A row kept only from
    /// the startup cache for such a pair is a ghost of an entry deleted
    /// elsewhere: drop it. A catalog-only row for it stops showing as
    /// "loading". Entries this session read or saved are never touched.
    private func applyICloudMissingStorageIDs(
        _ missingStorageIDs: Set<String>
    ) async {
        let newlyMissing = missingStorageIDs.subtracting(iCloudMissingStorageIDs)
        iCloudMissingStorageIDs = missingStorageIDs
        guard !newlyMissing.isEmpty else { return }
        let ghosts = newlyMissing.intersection(unverifiedRetainedStartupStorageIDs)
        let deletions = ghosts.compactMap {
            versionedState.logicalID(storageID: $0)
        }
        let hiddenPlaceholders = newlyMissing.filter {
            versionedState.logicalID(storageID: $0) == nil || ghosts.contains($0)
        }
        timelineCatalogPendingStorageIDs.subtract(hiddenPlaceholders)
        if deletions.isEmpty {
            applyReloadedCollections(
                EntryCollections(
                    active: versionedState.activeEntries,
                    trash: versionedState.trashEntries
                ),
                verifiedCanonical: false
            )
        } else {
            _ = await applyRepositoryChanges(
                JournalMutationChangeSet(deletions: deletions),
                isICloudReceive: true
            )
        }
    }

    private func applyTimelineCatalog(_ catalog: JournalTimelineCatalog) {
        let catalogEntries = catalog.active + catalog.trash
        if !catalogEntries.isEmpty {
            InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                .timelineCatalogReadable,
                anonymousCount: catalogEntries.count
            )
        }
        hasLoadedTimelineCatalog = true
        timelineCatalogEntriesByStorageID = Dictionary(
            uniqueKeysWithValues: catalogEntries.map { ($0.entryID, $0) }
        )
        // A startup snapshot is only an offline presentation cache. Keep every
        // catalog row pending until the exact authenticated pair has arrived
        // from this iCloud root; otherwise stale cached rows become editable
        // before their live revision has been checked.
        let canonicalStorageIDs: Set<String> = isShowingCachedStartupSnapshot
            ? iCloudVerifiedStorageIDs
            : Set(
                (versionedState.active + versionedState.trash)
                    .map(\.locator.storageBasename)
            ).subtracting(unverifiedRetainedStartupStorageIDs)
        timelineCatalogPendingStorageIDs = Set(catalogEntries.map(\.entryID))
            .union(timelineInventoryEntriesByStorageID.keys)
            .subtracting(canonicalStorageIDs)
            .subtracting(missingCatalogOnlyStorageIDs)
        iCloudTextHydrationTotal = catalogEntries.count
        iCloudTextHydrationCompleted = canonicalStorageIDs
            .intersection(Set(catalogEntries.map(\.entryID)))
            .count
        applyReloadedCollections(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            ),
            verifiedCanonical: !isShowingCachedStartupSnapshot
        )
        statusMessage = iCloudTextHydrationCompleted < iCloudTextHydrationTotal
            ? "Syncing journal text \(iCloudTextHydrationCompleted) of \(iCloudTextHydrationTotal)"
            : "Journal text is up to date"
        scheduleMissingEntryRecoveryImportIfNeeded()
    }

    private func applyICloudEntryInventory(
        _ inventory: ICloudEntryInventorySnapshot
    ) {
        if let active = inventory.activeStorageIDs {
            iCloudActiveInventoryStorageIDs = Set(active)
        }
        if let trash = inventory.trashedStorageIDs {
            iCloudTrashInventoryStorageIDs = Set(trash)
        }
        let allStorageIDs = iCloudActiveInventoryStorageIDs
            .union(iCloudTrashInventoryStorageIDs)
        var placeholders: [String: JournalEntry] = [:]
        for storageID in allStorageIDs {
            guard let placeholder = makeICloudInventoryPlaceholder(
                storageID: storageID,
                isTrashed: iCloudTrashInventoryStorageIDs.contains(storageID)
            ) else { continue }
            placeholders[storageID] = placeholder
        }
        timelineInventoryEntriesByStorageID = placeholders
        let canonicalStorageIDs = Set(
            (versionedState.active + versionedState.trash)
                .map(\.locator.storageBasename)
        )
        .subtracting(unverifiedRetainedStartupStorageIDs)
        .union(iCloudVerifiedStorageIDs)
        timelineCatalogPendingStorageIDs.formUnion(placeholders.keys)
        timelineCatalogPendingStorageIDs.subtract(canonicalStorageIDs)
        timelineCatalogPendingStorageIDs.subtract(missingCatalogOnlyStorageIDs)
        applyReloadedCollections(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            ),
            verifiedCanonical: false
        )
        if inventory.activeStorageIDs != nil,
           inventory.trashedStorageIDs != nil {
            stopInitialICloudEntryLoad()
            if inventory.knownStorageIDs.isEmpty {
                statusMessage = "Journal is up to date"
            }
            didReceiveCompleteICloudInventory = true
            scheduleMissingEntryRecoveryImportIfNeeded()
        }
    }

    private func makeICloudInventoryPlaceholder(
        storageID: String,
        isTrashed: Bool
    ) -> JournalEntry? {
        guard let locator = try? StorageLocator(
            legacyStorageBasename: storageID
        ),
        let date = DateFormatting.day(from: locator.dateString),
        let logicalID = try? EntryID.legacyCompatible(
            storageBasename: storageID
        ) else { return nil }
        let sidecar = JournalSidecar(
            entryID: storageID,
            date: locator.dateString,
            title: "Loading entry…",
            pinnedMedia: [],
            hiddenMedia: [],
            mediaRefs: [],
            isTrashed: isTrashed,
            updatedAt: .distantPast,
            logicalEntryID: logicalID
        )
        return JournalEntry(
            date: date,
            body: "",
            sidecar: sidecar,
            entryID: storageID
        )
    }

    nonisolated private static var customJournalRootsRequireSecurityScope: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    nonisolated private static func shouldDeferStoredICloudRootUntilContainerResolution(
        _ url: URL
    ) -> Bool {
        #if os(iOS)
        return JournalStore.isAppOwnedICloudContainerLikeRoot(url)
        #else
        return false
        #endif
    }

    nonisolated private static func bootstrapJournalRootID(
        for url: URL,
        bookmarkData: Data?
    ) -> JournalRootID {
        _ = bookmarkData
        if allowsMissingManagedJournalRoot(url) {
            return managedJournalRootID(for: url)
        }
        return (try? JournalRootID.descriptorAnchored(at: url))
            ?? JournalRootID(identityMaterial: UUID().uuidString)
    }

    nonisolated private static func managedJournalRootID(for url: URL) -> JournalRootID {
        JournalRootID(
            identityMaterial: "managed-root:\(JournalStore.canonicalRootIdentity(for: url))"
        )
    }

    nonisolated private static func allowsMissingManagedJournalRoot(_ url: URL) -> Bool {
        let identity = JournalStore.canonicalRootIdentity(for: url)
        if isIsolatedUITestJournalRoot(url) {
            return true
        }
        #if LOCALJOURNAL_LOCAL_BUILD && os(macOS)
        let defaultRoot = JournalStore.localDevelopmentRootURL()
        #else
        let defaultRoot = JournalStore.defaultRootURL()
        #endif
        if identity == JournalStore.canonicalRootIdentity(for: defaultRoot) {
            return true
        }
        if let appICloudRoot = preferredAppICloudRootURL(),
           identity == JournalStore.canonicalRootIdentity(for: appICloudRoot) {
            return true
        }
        return false
    }

    nonisolated private static func isIsolatedUITestJournalRoot(_ url: URL) -> Bool {
        #if UI_TEST_SUPPORT
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              let rawSuffix = ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"]
        else { return false }
        let suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty,
              suffix.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).contains($0)
              }),
              let documents = JournalStore.isolatedUITestDocumentsRootURL(
                  environment: ProcessInfo.processInfo.environment
              )
        else { return false }
        let expected = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)",
            isDirectory: true
        )
        return JournalStore.canonicalRootIdentity(for: url)
            == JournalStore.canonicalRootIdentity(for: expected)
        #else
        _ = url
        return false
        #endif
    }

    nonisolated private static func isIsolatedUITestTimelineCloneRoot(_ url: URL) -> Bool {
        #if UI_TEST_SUPPORT
        guard ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"
        ] == "1",
              ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE"
        ] == "1",
              let rawSuffix = ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"
              ],
              let documents = JournalStore.isolatedUITestDocumentsRootURL(
                  environment: ProcessInfo.processInfo.environment
              )
        else { return false }
        let suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty,
              suffix.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).contains($0)
              })
        else { return false }
        let expected = documents.appendingPathComponent(
            "LocalJournalUITests-\(suffix)-TimelineClone",
            isDirectory: true
        )
        return JournalStore.canonicalRootIdentity(for: url)
            == JournalStore.canonicalRootIdentity(for: expected)
        #else
        _ = url
        return false
        #endif
    }

    nonisolated private static func validateReadableJournalRoot(
        _ url: URL,
        allowsMissingManagedRoot: Bool
    ) throws {
        guard url.isFileURL else { throw JournalRootAccessError.unavailable }
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        )
        guard exists else {
            if allowsMissingManagedRoot { return }
            throw JournalRootAccessError.unavailable
        }
        guard isDirectory.boolValue else { throw JournalRootAccessError.notDirectory }
        let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else { throw JournalRootAccessError.symbolicLink }
        do {
            _ = try FileManager.default.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSPOSIXErrorDomain,
               nsError.code == Int(EACCES) || nsError.code == Int(EPERM) {
                throw JournalRootAccessError.permissionDenied
            }
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == NSFileReadNoPermissionError {
                throw JournalRootAccessError.permissionDenied
            }
            throw error
        }
    }

    nonisolated private static func prepareCandidateJournalRootIfNeeded(
        _ validated: ValidatedJournalRoot
    ) throws -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(
            atPath: validated.url.path,
            isDirectory: &isDirectory
        )
        if !exists {
            guard validated.allowsMissingManagedRoot,
                  allowsMissingManagedJournalRoot(validated.url) else {
                throw JournalRootAccessError.unavailable
            }
            try FileManager.default.createDirectory(
                at: validated.url,
                withIntermediateDirectories: true
            )
        }
        try validateReadableJournalRoot(
            validated.url,
            allowsMissingManagedRoot: false
        )
        return try JournalRepositoryComposition
            .prepareIsolatedUITestOwnershipIfAllowed(at: validated.url)
    }

    private func applyReloadedCollections(
        _ collections: EntryCollections,
        verifiedCanonical: Bool = true,
        preservingSelectedLogicalID: EntryID? = nil
    ) {
        _ = beginSelectionTransaction()
        let canonicalStorageIDs = Set(
            (collections.active + collections.trash).map(\.id)
        )
        if verifiedCanonical {
            // Cached rows this session has not read back stay non-editable.
            timelineCatalogPendingStorageIDs.subtract(
                canonicalStorageIDs.subtracting(
                    unverifiedRetainedStartupStorageIDs
                )
            )
        }
        let presentedCollections = collectionsIncludingTimelineCatalog(collections)
        entries = presentedCollections.active
        trashEntries = presentedCollections.trash
        InstalledLaunchPerformanceProbe.shared.markFirstTimelineOutlineApplied(
            outlineCount: presentedCollections.active.count
                + presentedCollections.trash.count
        )
        InstalledLaunchPerformanceProbe.shared.markJournalContentVisible(
            entryCount: presentedCollections.active.count
                + presentedCollections.trash.count
        )
        isLoadingEntries = false
        entryLoadError = nil

        // A full external/foreground snapshot may remove or relocate the
        // editor's storage basename. Keep the loaded editor base and draft
        // selection intact until its CAS save resolves; replacing selection
        // here would make SwiftUI discard the unsaved draft after the fact.
        if hasUnsavedEditorDraft || isEditingFirstInstallDraft {
            return
        }

        let visible = isShowingTrash
            ? presentedCollections.trash
            : presentedCollections.active
        let visibleIDs = Set(visible.map(\.id))
        let retainedSelectedEntryIDs = selectedEntryIDs.intersection(visibleIDs)
        if retainedSelectedEntryIDs != selectedEntryIDs {
            selectedEntryIDs = retainedSelectedEntryIDs
        }
        if let selectionAnchorEntryID, !visibleIDs.contains(selectionAnchorEntryID) {
            self.selectionAnchorEntryID = nil
        }

        let preservedStorageID = preservingSelectedLogicalID.flatMap {
            versionedState.entry(logicalID: $0)?.locator.storageBasename
        }
        let selected = preservedStorageID.flatMap { storageID in
            visible.first(where: { $0.id == storageID })
        }
            ?? visible.first(where: { $0.id == selectedEntry.id })
            ?? visible.first(where: {
                Calendar.current.isDate($0.date, inSameDayAs: selectedDate)
            })
        if let selected {
            if selectedEntry != selected {
                selectedEntry = selected
            }
            if selectedEntryIDs.isEmpty {
                replaceEntrySelection(with: selected)
            }
            if dayMedia != selected.sidecar.mediaRefs {
                dayMedia = selected.sidecar.mediaRefs
            }
        } else {
            let emptySelection = JournalEntry(date: selectedDate)
            if selectedEntry != emptySelection {
                selectedEntry = emptySelection
            }
            clearEntrySelection()
            if !dayMedia.isEmpty {
                dayMedia = []
            }
        }
    }

    /// Missing pairs with no row of their own: only a catalog or index line
    /// still lists them, so they must not show as "loading" placeholders.
    private var missingCatalogOnlyStorageIDs: Set<String> {
        iCloudMissingStorageIDs.filter {
            versionedState.logicalID(storageID: $0) == nil
        }
    }

    /// The journal as it may be saved for the next launch or published to
    /// the shared timeline catalog. A cached row this session never read back
    /// is dropped when the pair is confirmed absent, or when the loaded
    /// catalog no longer lists it; otherwise a deleted entry would be saved
    /// and published again from this device's cache.
    private func streamedStateForPersistence() -> VersionedJournalState {
        let droppable = unverifiedRetainedStartupStorageIDs.filter {
            iCloudMissingStorageIDs.contains($0)
                || (hasLoadedTimelineCatalog
                    && timelineCatalogEntriesByStorageID[$0] == nil)
        }
        guard !droppable.isEmpty else { return versionedState }
        var state = versionedState
        for storageID in droppable {
            if let logicalID = state.logicalID(storageID: storageID) {
                state.remove(logicalID)
            }
        }
        return state
    }

    private func collectionsIncludingTimelineCatalog(
        _ canonical: EntryCollections
    ) -> EntryCollections {
        let canonicalStorageIDs = Set((canonical.active + canonical.trash).map(\.id))
        let catalogStorageIDs = Set(timelineCatalogEntriesByStorageID.keys)
        var placeholdersByStorageID = timelineInventoryEntriesByStorageID
            .filter {
                timelineCatalogPendingStorageIDs.contains($0.key)
                    && !canonicalStorageIDs.contains($0.key)
                    && (!hasLoadedTimelineCatalog
                        || catalogStorageIDs.contains($0.key))
            }
        for catalogEntry in timelineCatalogEntriesByStorageID.values
        where timelineCatalogPendingStorageIDs.contains(catalogEntry.entryID)
            && !canonicalStorageIDs.contains(catalogEntry.entryID) {
            placeholdersByStorageID[catalogEntry.entryID] = catalogEntry.placeholderEntry
        }
        let placeholders = Array(placeholdersByStorageID.values)
        return EntryCollections(
            active: (canonical.active + placeholders
                .filter { !$0.sidecar.isTrashed })
                .sorted(by: Self.timelineEntrySort),
            trash: (canonical.trash + placeholders
                .filter(\.sidecar.isTrashed))
                .sorted(by: Self.timelineEntrySort)
        )
    }

    private static func timelineEntrySort(
        _ left: JournalEntry,
        _ right: JournalEntry
    ) -> Bool {
        if left.date != right.date { return left.date > right.date }
        return left.entryID < right.entryID
    }

    private func clearAppliedJournalRootState() {
        #if UI_TEST_SUPPORT
        resetUITestOrphanedTimelineInventoryState()
        #endif
        resetPhotoLibraryChangeObservationState()
        resetICloudContainerResolutionState()
        _ = beginSelectionTransaction()
        if entryLoadPresentationGeneration < UInt64.max {
            entryLoadPresentationGeneration += 1
        }
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        iCloudEntryHydrationCoordinator?.stop()
        iCloudEntryHydrationCoordinator = nil
        firstInstallDraftCloudProtectionGenerationByEntryID.removeAll()
        lastPublishedFirstInstallDraftGenerations.removeAll()
        cancelProductionWritingPreparation()
        cancelFirstInstallDraftPromotion()
        cancelTimelineMediaIndexing()
        cancelPendingRepositoryReconciliations()
        discardDeferredPendingRepositoryOperations()
        pendingRepositoryReconciliationTasks.removeAll()
        journalMutationConflictsByID.removeAll()
        stopInitialICloudEntryLoad()
        repositorySession = nil
        productionAccessController = nil
        liveProductionWriter = nil
        productionBackupProvider = nil
        timelineCatalogPublisher = nil
        productionAccessSnapshot = nil
        setAuthoritativeBranchSnapshot(nil, creationDates: [:])
        resolvingAuthoritativeBranchEntryID = nil
        conflictInboxSnapshot = nil
        importingConflictOccurrenceToken = nil
        journalRepositoryRootID = nil
        draftRecoveryStore = nil
        draftRecoveryRecords = []
        draftRecoveryHealth = .unavailable
        publishDraftRecoveryChange()
        versionedState = VersionedJournalState()
        journalStateICloudIdentityFingerprint = nil
        #if os(macOS)
        macAppliedEntryTreeStamps = nil
        #endif
        repositoryWriterAvailability = .writerActivationRequired
        isShowingCachedStartupSnapshot = false
        isShowingLegacyStartupProjection = false
        timelineCatalogEntriesByStorageID = [:]
        hasLoadedTimelineCatalog = false
        timelineInventoryEntriesByStorageID = [:]
        timelineCatalogPendingStorageIDs = []
        iCloudVerifiedStorageIDs = []
        iCloudActiveInventoryStorageIDs = []
        iCloudTrashInventoryStorageIDs = []
        iCloudTextHydrationCompleted = 0
        iCloudTextHydrationTotal = 0
        iCloudTextHydrationUnreadable = 0
        iCloudTextHydrationMissing = 0
        iCloudMissingStorageIDs = []
        unverifiedRetainedStartupStorageIDs = []
        localCommitSequenceByStorageID = [:]
        entries = []
        trashEntries = []
        customTemplates = []
        locationNames = []
        selectedEntry = JournalEntry(date: selectedDate)
        clearEntrySelection()
        dayMedia = []
        isLoadingEntries = false
        isLoadingDayMedia = false
    }

    private func closeJournalSession(reason: JournalRootCloseReason) async {
        guard let session = rootCoordinator.snapshot().currentSession else { return }
        let expectedRepositorySessionID = repositorySession?.id
        guard let transition = mutationAdmissionGate.closeAdmission(
            for: expectedRepositorySessionID
        ) else {
            return
        }
        let hadUnsavedEditorDraft = hasUnsavedEditorDraft
        if journalRootSessionGeneration < UInt64.max {
            journalRootSessionGeneration += 1
        }
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        cancelProductionWritingPreparation()
        cancelTimelineMediaIndexing()
        cancelPendingRepositoryReconciliations()
        let drainOutcome = await mutationAdmissionGate.waitUntilDrained(
            for: transition,
            timeout: rootMutationDrainTimeout
        )
        let effectiveDrainOutcome: JournalSessionMutationGate.DrainWaitOutcome =
            Task.isCancelled ? .cancelled : drainOutcome
        guard effectiveDrainOutcome == .drained else {
            _ = mutationAdmissionGate.cancelTransition(transition)
            restoreInterruptedCloseState(
                session: session,
                hadUnsavedEditorDraft: hadUnsavedEditorDraft
            )
            publishDeferredPendingRepositoryOperationsIfReopened(
                expectedRootSession: session,
                expectedRepositorySession: expectedRepositorySessionID
            )
            recordRootDrainFailure(
                label: "Closing journal",
                outcome: effectiveDrainOutcome
            )
            return
        }
        guard !hadUnsavedEditorDraft, !hasUnsavedEditorDraft else {
            _ = mutationAdmissionGate.cancelTransition(transition)
            restoreInterruptedCloseState(
                session: session,
                hadUnsavedEditorDraft: hadUnsavedEditorDraft
            )
            publishDeferredPendingRepositoryOperationsIfReopened(
                expectedRootSession: session,
                expectedRepositorySession: expectedRepositorySessionID
            )
            statusMessage = "The journal became unavailable. Your unsaved draft remains open for recovery."
            return
        }
        guard mutationAdmissionGate.claimAfterDrain(transition) else {
            restoreInterruptedCloseState(
                session: session,
                hadUnsavedEditorDraft: hadUnsavedEditorDraft
            )
            return
        }
        _ = rootCoordinator.closeCurrentSession(reason: reason) { _ in
            self.journalRootSessionGeneration = self.rootCoordinator.snapshot().rootGeneration
            self.hasUnsavedEditorDraft = false
            self.clearAppliedJournalRootState()
        }
        mutationAdmissionGate.invalidate()
    }

    private func restoreInterruptedCloseState(
        session: JournalRootSessionIdentity,
        hadUnsavedEditorDraft: Bool
    ) {
        guard rootCoordinator.isCurrent(session) else { return }
        journalRootSessionGeneration = session.rootGeneration
        hasUnsavedEditorDraft = hasUnsavedEditorDraft || hadUnsavedEditorDraft
    }

    private var rootMutationDrainTimeout: Duration {
        #if UI_TEST_SUPPORT
        guard shouldExposeUITestRootCloseTimeoutControl else {
            return .seconds(8)
        }
        if let configuredMilliseconds = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT_MS"
        ].flatMap(Int64.init) {
            return .milliseconds(
                min(max(configuredMilliseconds, 50), 10_000)
            )
        }
        return .milliseconds(300)
        #else
        return .seconds(8)
        #endif
    }

    nonisolated private static var uiTestEntryLoadDelaySeconds: TimeInterval {
        #if UI_TEST_SUPPORT
        guard let rawValue = ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ENTRY_LOAD_DELAY_SECONDS"],
              let seconds = TimeInterval(rawValue)
        else {
            return 0
        }
        return max(0, min(seconds, 60))
        #else
        return 0
        #endif
    }

    private func scheduleInitialTimelineMediaIndex(for loadedEntries: [JournalEntry]) {
        #if os(iOS)
        let initialEntries = Array(loadedEntries.prefix(6))
        let scheduler = scheduler
        Task { [weak self] in
            try? await scheduler.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run {
                self?.ensureTimelineMediaIndexed(for: initialEntries)
            }
        }
        #else
        ensureTimelineMediaIndexed(for: Array(loadedEntries.prefix(18)))
        #endif
    }

    nonisolated private static func replacementEntry(
        afterRemoving entryID: String,
        previousEntries: [JournalEntry],
        activeEntries: [JournalEntry]
    ) -> JournalEntry? {
        replacementEntry(
            afterRemoving: [entryID],
            previousEntries: previousEntries,
            activeEntries: activeEntries
        )
    }

    nonisolated private static func replacementEntry(
        afterRemoving entryIDs: Set<String>,
        previousEntries: [JournalEntry],
        activeEntries: [JournalEntry]
    ) -> JournalEntry? {
        guard !entryIDs.isEmpty else { return activeEntries.first }
        guard let removedIndex = previousEntries.firstIndex(where: { entryIDs.contains($0.id) }) else {
            return activeEntries.first
        }

        var laterIndex = previousEntries.index(after: removedIndex)
        while laterIndex < previousEntries.endIndex {
            let candidate = previousEntries[laterIndex]
            if !entryIDs.contains(candidate.id),
               activeEntries.contains(where: { $0.id == candidate.id }) {
                return candidate
            }
            laterIndex = previousEntries.index(after: laterIndex)
        }

        var earlierIndex = removedIndex
        while earlierIndex > previousEntries.startIndex {
            previousEntries.formIndex(before: &earlierIndex)
            let candidate = previousEntries[earlierIndex]
            if !entryIDs.contains(candidate.id),
               activeEntries.contains(where: { $0.id == candidate.id }) {
                return candidate
            }
        }
        return activeEntries.first
    }

    private func replaceEntrySelection(with entry: JournalEntry) {
        selectedEntryIDs = [entry.id]
        selectionAnchorEntryID = entry.id
    }

    private func clearEntrySelection() {
        selectedEntryIDs = []
        selectionAnchorEntryID = nil
    }

    func clearManualEntrySelection() {
        clearEntrySelection()
    }

    func beginManualEntrySelection(with entry: JournalEntry) {
        replaceEntrySelection(with: entry)
    }

    func selectAllVisibleEntries(inTrash: Bool = false) {
        let visibleEntries = inTrash ? filteredTrashEntries : filteredEntries
        selectedEntryIDs = Set(visibleEntries.map(\.id))
        selectionAnchorEntryID = visibleEntries.first?.id
    }

    func toggleManualEntrySelection(_ entry: JournalEntry, inTrash: Bool = false) {
        let visibleEntries = inTrash ? filteredTrashEntries : filteredEntries
        guard visibleEntries.contains(where: { $0.id == entry.id }) else { return }
        if selectedEntryIDs.contains(entry.id) {
            selectedEntryIDs.remove(entry.id)
            if selectionAnchorEntryID == entry.id {
                selectionAnchorEntryID = selectedEntryIDs.first
            }
        } else {
            selectedEntryIDs.insert(entry.id)
            selectionAnchorEntryID = entry.id
        }
        if selectedEntryIDs.isEmpty {
            selectionAnchorEntryID = nil
        }
    }

    private func beginSelectionTransaction() -> Int {
        photoLibraryChangeDebounceTask?.cancel()
        photoLibraryChangeDebounceTask = nil
        selectionGeneration += 1
        return selectionGeneration
    }

    private func extendEntrySelection(to entry: JournalEntry, visibleEntries: [JournalEntry]) {
        let anchorID = selectionAnchorEntryID ?? selectedEntry.id
        guard let targetIndex = visibleEntries.firstIndex(where: { $0.id == entry.id }) else {
            replaceEntrySelection(with: entry)
            return
        }
        guard let anchorIndex = visibleEntries.firstIndex(where: { $0.id == anchorID }) else {
            replaceEntrySelection(with: entry)
            return
        }

        let bounds = min(anchorIndex, targetIndex)...max(anchorIndex, targetIndex)
        selectedEntryIDs = Set(visibleEntries[bounds].map(\.id))
    }

    private func runStoreIO<T: Sendable>(
        _ label: String,
        timeoutSeconds: TimeInterval = 2,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let result: Result<T, Error> = await withCheckedContinuation { continuation in
            let box = StoreIOContinuationBox(continuation)
            DispatchQueue.global(qos: .userInitiated).async {
                box.resume(with: Result { try operation() })
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds) {
                box.resume(with: .failure(JournalAppIOError.timedOut(label)))
            }
        }
        return try result.get()
    }

    private func runSerializedOperation<T: Sendable>(
        _ label: String,
        lane: JournalOperationLane,
        pendingAfterSeconds: TimeInterval = 2,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let operationID = UUID()
        return try await JournalMutationRunner.run(
            operationID: operationID,
            lane: lane,
            label: label,
            pendingAfter: pendingAfterSeconds,
            onState: { [weak self] state in
                await self?.recordJournalMutationState(state)
            },
            operation: operation
        )
    }

    private func runJournalMutation<T: Sendable>(
        _ label: String,
        store: JournalStore,
        pendingAfterSeconds: TimeInterval = 2,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        guard canMutateJournal else {
            throw JournalAppIOError.journalReadOnly(
                repositoryWriterAvailability.unavailableReason ?? "This journal is read-only."
            )
        }
        guard let rootSession = rootCoordinator.snapshot().currentSession,
              let repositorySessionID = repositorySession?.id,
              store.rootURL.standardizedFileURL == self.store.rootURL.standardizedFileURL,
              let admission = mutationAdmissionGate.acquire(
                  for: repositorySessionID
              )
        else {
            throw JournalAppIOError.mutationAdmissionClosed
        }
        guard canMutateJournal,
              rootCoordinator.isCurrent(rootSession),
              self.repositorySession?.id == repositorySessionID,
              store.rootURL.standardizedFileURL == self.store.rootURL.standardizedFileURL
        else {
            mutationAdmissionGate.release(admission)
            throw JournalAppIOError.mutationAdmissionClosed
        }
        do {
            let value = try await runSerializedOperation(
                label,
                lane: .canonicalJournal(rootURL: store.rootURL),
                pendingAfterSeconds: pendingAfterSeconds,
                operation: operation
            )
            mutationAdmissionGate.release(admission)
            return value
        } catch {
            mutationAdmissionGate.release(admission)
            throw error
        }
    }

    private func runSearchCacheMutation<T: Sendable>(
        _ label: String,
        pendingAfterSeconds: TimeInterval = 2,
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await runSerializedOperation(
            label,
            lane: .searchCache,
            pendingAfterSeconds: pendingAfterSeconds,
            operation: operation
        )
    }

    private func runBackupOperation<T: Sendable>(
        _ label: String,
        pendingAfterSeconds: TimeInterval = 2,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let operationID = UUID()
        recordJournalMutationState(.running(operationID: operationID, label: label))
        let scheduler = scheduler
        let pendingNotice = Task { [weak self] in
            let seconds = max(0, pendingAfterSeconds)
            if seconds > 0 {
                try? await scheduler.sleep(
                    nanoseconds: UInt64(
                        min(seconds * 1_000_000_000, Double(UInt64.max))
                    )
                )
            }
            guard !Task.isCancelled else { return }
            self?.recordJournalMutationState(
                .pending(operationID: operationID, label: label)
            )
        }
        do {
            let value = try await operation()
            pendingNotice.cancel()
            await pendingNotice.value
            recordJournalMutationState(.succeeded(operationID: operationID, label: label))
            return value
        } catch {
            pendingNotice.cancel()
            await pendingNotice.value
            recordJournalMutationState(
                .failed(
                    operationID: operationID,
                    label: label,
                    message: error.userSafeDescription
                )
            )
            throw error
        }
    }

    private func recordJournalMutationState(_ state: JournalMutationState) {
        let operationID: UUID
        let label: String
        switch state {
        case let .running(id, operationLabel),
             let .pending(id, operationLabel),
             let .succeeded(id, operationLabel):
            operationID = id
            label = operationLabel
        case let .recoveryRequired(id, operationLabel, _),
             let .failed(id, operationLabel, _):
            operationID = id
            label = operationLabel
        }
        journalMutationStatesByID[operationID] = state

        if case .running = state {
            visibleJournalMutationID = operationID
            journalMutationState = state
            return
        }

        guard visibleJournalMutationID == operationID else {
            return
        }
        journalMutationState = state
        if case .pending = state {
            statusMessage = "\(label) is still working…"
            return
        }

        if statusMessage == "\(label) is still working…" {
            statusMessage = "Ready"
        }
        visibleJournalMutationID = nil

        if journalMutationStatesByID.count > 64 {
            journalMutationStatesByID = journalMutationStatesByID.filter { id, mutationState in
                id == operationID || id == visibleJournalMutationID || {
                    if case .running = mutationState { return true }
                    if case .pending = mutationState { return true }
                    return false
                }()
            }
            journalMutationConflictsByID = journalMutationConflictsByID.filter {
                journalMutationStatesByID[$0.key] != nil
            }
        }
    }

    private func activeRepositoryContext() -> ActiveRepositoryContext? {
        guard let rootSession = rootCoordinator.snapshot().currentSession,
              repositorySession != nil
        else {
            statusMessage = "The journal repository is unavailable."
            return nil
        }
        guard let repositorySession = activeWritableRepositorySession() else {
            statusMessage = repositoryWriterAvailability.unavailableReason ?? "This journal is read-only."
            return nil
        }
        return ActiveRepositoryContext(
            rootSession: rootSession,
            repositorySessionID: repositorySession.id,
            repository: repositorySession.repository,
            mutations: repositorySession.mutations
        )
    }

    @discardableResult
    private func performRepositoryMutation(
        _ label: String,
        expectedRootSession: JournalRootSessionIdentity? = nil,
        expectedRepositorySessionID: JournalRepositorySessionID? = nil,
        requiresCleanEditorDraft: Bool = false,
        usesUITestMetadataAdmissionBarrier: Bool = false,
        operation: @escaping @Sendable (JournalRepositoryMutationService) async -> JournalRepositoryMutationResolution
    ) async -> JournalRepositoryMutationResolution? {
        await executeRepositoryMutation(
            label,
            expectedRootSession: expectedRootSession,
            expectedRepositorySessionID: expectedRepositorySessionID,
            requiresCleanEditorDraft: requiresCleanEditorDraft,
            usesUITestMetadataAdmissionBarrier: usesUITestMetadataAdmissionBarrier,
            operation: operation
        )?.resolution
    }

    /// The session admission is acquired before the draft-recovery scope. The
    /// repository callback then runs while both are held, so the lock order is
    /// always session -> recovery -> coordinator -> repository root lock. The
    /// recovery lease is released before projection or reconciliation work.
    @discardableResult
    private func performDraftRepositoryMutation(
        _ label: String,
        recoveryRecord: JournalDraftRecoveryRecord,
        kind: JournalDraftRepositoryMutationKind,
        operation: @escaping @Sendable (JournalRepositoryMutationService) async -> JournalRepositoryMutationResolution
    ) async -> JournalRepositoryMutationExecution? {
        await executeRepositoryMutation(
            label,
            draftRecoveryRecord: recoveryRecord,
            draftMutationKind: kind,
            operation: operation
        )
    }

    @discardableResult
    private func executeRepositoryMutation(
        _ label: String,
        expectedRootSession: JournalRootSessionIdentity? = nil,
        expectedRepositorySessionID: JournalRepositorySessionID? = nil,
        requiresCleanEditorDraft: Bool = false,
        usesUITestMetadataAdmissionBarrier: Bool = false,
        draftRecoveryRecord: JournalDraftRecoveryRecord? = nil,
        draftMutationKind: JournalDraftRepositoryMutationKind? = nil,
        operation: @escaping @Sendable (JournalRepositoryMutationService) async -> JournalRepositoryMutationResolution
    ) async -> JournalRepositoryMutationExecution? {
        if usesUITestMetadataAdmissionBarrier,
           shouldExposeUITestMetadataAdmissionBarrierControl {
            didUITestMetadataAdmissionRejectDirtyDraft = false
        }
        guard !requiresCleanEditorDraft || !hasUnsavedEditorDraft else {
            statusMessage = "Save the current text draft before changing entry metadata."
            return nil
        }
        guard let context = activeRepositoryContext() else { return nil }
        // Saving state loaded under the previous Apple Account would copy it
        // into the signed-in account's journal (as an edit or a conflict
        // copy). The account-change reopen replaces that state first.
        if JournalStore.isAppICloudContainerRoot(store.rootURL),
           JournalICloudIdentityBinding.hasDefinitelyChanged(
            bound: journalStateICloudIdentityFingerprint,
            current: Self.currentICloudIdentityFingerprint()
           ) {
            statusMessage = "Your Apple Account changed. Saving is paused."
            if !hasUnsavedEditorDraft || isEditingFirstInstallDraft {
                Task { await self.reconcileICloudIdentityIfChanged() }
            }
            return nil
        }
        guard (expectedRootSession == nil
                || context.rootSession == expectedRootSession),
              (expectedRepositorySessionID == nil
                || context.repositorySessionID == expectedRepositorySessionID)
        else {
            statusMessage = "The journal folder changed before the operation began."
            return nil
        }
        if requiresCleanEditorDraft {
            if usesUITestMetadataAdmissionBarrier
                || !shouldExposeUITestMetadataAdmissionBarrierControl {
                await applyUITestMetadataAdmissionDelayIfNeeded()
            }
            guard !Task.isCancelled else { return nil }
        }
        guard let admission = mutationAdmissionGate.acquire(
            for: context.repositorySessionID
        ) else {
            statusMessage = "A journal folder transition is in progress."
            return nil
        }
        guard canMutateJournal,
              (!requiresCleanEditorDraft || !hasUnsavedEditorDraft),
              rootCoordinator.isCurrent(context.rootSession),
              repositorySession?.id == context.repositorySessionID,
              (expectedRootSession == nil
                || context.rootSession == expectedRootSession),
              (expectedRepositorySessionID == nil
                || context.repositorySessionID == expectedRepositorySessionID)
        else {
            if usesUITestMetadataAdmissionBarrier,
               hasUnsavedEditorDraft,
               shouldExposeUITestMetadataAdmissionBarrierControl {
                didUITestMetadataAdmissionRejectDirtyDraft = true
            }
            statusMessage = requiresCleanEditorDraft && hasUnsavedEditorDraft
                ? "Save the current text draft before changing entry metadata."
                : repositoryWriterAvailability.unavailableReason
                    ?? "A journal folder transition is in progress."
            mutationAdmissionGate.release(admission)
            return nil
        }
        let presentationID = UUID()
        let indeterminateDraftRecoveryMessage = "The journal operation completed, but Daypost could not verify the recovery lease release. Restart Daypost before saving again."
        recordJournalMutationState(.running(operationID: presentationID, label: label))
        let execution: JournalRepositoryMutationExecution
        if let draftRecoveryRecord {
            guard let draftMutationKind,
                  draftRecoveryRecord.rootID == journalRepositoryRootID,
                  let recoveryStore = draftRecoveryStore
            else {
                let message = "Local draft recovery is unavailable for this journal. The save was blocked and the editor remains open."
                setDraftRecoveryHealth(.failed(message: message))
                publishDraftRecoveryChange()
                statusMessage = message
                recordJournalMutationState(
                    .failed(
                        operationID: presentationID,
                        label: label,
                        message: message
                    )
                )
                mutationAdmissionGate.release(admission)
                return nil
            }

            do {
                let scopedResult = try await recoveryStore.withConfirmedJournalMutation(
                    draftRecoveryRecord
                ) { [weak self] in
                    await self?.recordUITestDraftRepositoryInvocation(
                        draftMutationKind
                    )
                    return await operation(context.mutations)
                }
                switch scopedResult {
                case .blocked(let block):
                    await handleBlockedDraftRepositoryMutation(
                        block,
                        record: draftRecoveryRecord,
                        recoveryStore: recoveryStore
                    )
                    recordJournalMutationState(
                        .failed(
                            operationID: presentationID,
                            label: label,
                            message: statusMessage
                        )
                    )
                    mutationAdmissionGate.release(admission)
                    return nil

                case .performed(let resolution, let release):
                    let effectiveDraftRecoveryRelease =
                        shouldInjectUITestDraftLeaseIndeterminate()
                            ? .indeterminate
                            : release
                    if JournalDraftRecoveryPresentationPolicy.disposition(
                        for: effectiveDraftRecoveryRelease
                    ) == .publishRecoveryRequiredOnly {
                        requireDraftRecoveryRestart(
                            indeterminateDraftRecoveryMessage
                        )
                        statusMessage = indeterminateDraftRecoveryMessage
                    }
                    upsertDraftRecoveryRecord(draftRecoveryRecord)
                    execution = JournalRepositoryMutationExecution(
                        resolution: resolution,
                        draftRecoveryRelease: effectiveDraftRecoveryRelease
                    )
                }
            } catch is CancellationError {
                let message = "The save was cancelled before it began. Your recovery draft was preserved."
                statusMessage = message
                recordJournalMutationState(
                    .failed(
                        operationID: presentationID,
                        label: label,
                        message: message
                    )
                )
                    mutationAdmissionGate.release(admission)
                return nil
            } catch let error as JournalDraftRecoveryError
                where error == .unsafeStorage {
                let message = "Local draft recovery entered a fail-closed state. Restart Daypost before saving again."
                requireDraftRecoveryRestart(message)
                publishDraftRecoveryChange()
                statusMessage = message
                recordJournalMutationState(
                    .recoveryRequired(
                        operationID: presentationID,
                        label: label,
                        message: message
                    )
                )
                mutationAdmissionGate.release(admission)
                return nil
            } catch {
                let message = "Local draft recovery could not be verified. The save was blocked and the editor remains open."
                setDraftRecoveryHealth(
                    .failed(
                        message: "Local draft recovery could not be verified before saving."
                    )
                )
                publishDraftRecoveryChange()
                statusMessage = message
                recordJournalMutationState(
                    .failed(
                        operationID: presentationID,
                        label: label,
                        message: message
                    )
                )
                mutationAdmissionGate.release(admission)
                return nil
            }
        } else {
            execution = JournalRepositoryMutationExecution(
                resolution: await operation(context.mutations),
                draftRecoveryRelease: nil
            )
        }
        let resolution = execution.resolution
        let presentationDisposition =
            JournalDraftRecoveryPresentationPolicy.disposition(
                for: execution.draftRecoveryRelease
            )
        guard rootCoordinator.isCurrent(context.rootSession),
              repositorySession?.id == context.repositorySessionID else {
            recordJournalMutationState(
                .failed(
                    operationID: presentationID,
                    label: label,
                    message: "The journal folder changed before the operation completed."
                )
            )
            mutationAdmissionGate.release(admission)
            return nil
        }
        let pendingAdmission: JournalSessionMutationGate.Admission?
        if case .pending = resolution {
            pendingAdmission = admission
        } else {
            pendingAdmission = nil
        }
        await consumeRepositoryResolution(
            resolution,
            context: context,
            label: label,
            presentationID: presentationID,
            pendingAdmission: pendingAdmission,
            publishesPresentationOutcome:
                presentationDisposition == .publishResolution
        )
        if presentationDisposition == .publishRecoveryRequiredOnly {
            statusMessage = indeterminateDraftRecoveryMessage
            recordJournalMutationState(
                .recoveryRequired(
                    operationID: presentationID,
                    label: label,
                    message: indeterminateDraftRecoveryMessage
                )
            )
            publishRepositoryMutationCompletion()
        }
        if pendingAdmission == nil {
            mutationAdmissionGate.release(admission)
        }
        return execution
    }

    private func recordUITestDraftRepositoryInvocation(
        _ kind: JournalDraftRepositoryMutationKind
    ) {
        guard shouldExposeUITestSaveEntryCallCount else { return }
        switch kind {
        case .canonicalEntry:
            uiTestSaveEntryCallCount += 1
        case .conflictCopy:
            uiTestSaveConflictCopyCallCount += 1
        }
    }

    private func handleBlockedDraftRepositoryMutation(
        _ block: JournalDraftRecoveryMutationBlock,
        record: JournalDraftRecoveryRecord,
        recoveryStore: JournalDraftRecoveryStore
    ) async {
        guard journalRepositoryRootID == record.rootID,
              draftRecoveryStore === recoveryStore
        else {
            statusMessage = "The journal folder changed before draft recovery could be reconciled."
            return
        }
        switch block {
        case .superseded(let latestGeneration):
            let previousGeneration = supersededDraftRecoveryBlocks[
                record.editorInstanceID
            ]?.latestGeneration ?? 0
            supersededDraftRecoveryBlocks[record.editorInstanceID] = (
                rootID: record.rootID,
                latestGeneration: max(previousGeneration, latestGeneration)
            )
            let latestResult = await Task.detached(priority: .utility) {
                Result {
                    try recoveryStore.load(
                        editorInstanceID: record.editorInstanceID
                    )
                }
            }.value
            if journalRepositoryRootID == record.rootID,
               draftRecoveryStore === recoveryStore,
               case .success(let latest?) = latestResult,
               latest.generation >= latestGeneration {
                upsertDraftRecoveryRecord(latest)
            } else if case .failure = latestResult {
                setDraftRecoveryHealth(
                    .failed(
                        message: "Local draft recovery could not verify its latest generation."
                    )
                )
                publishDraftRecoveryChange()
            }
            statusMessage = "A newer local draft generation exists. This stale save was blocked."

        case .discarded(let latestGeneration):
            draftRecoveryRecords.removeAll {
                $0.editorInstanceID == record.editorInstanceID
                    && $0.generation <= latestGeneration
            }
            setDraftRecoveryHealth(
                .ready(recordCount: draftRecoveryRecords.count)
            )
            publishDraftRecoveryChange()
            statusMessage = "This draft was discarded in another window. The save was blocked and the editor remains open."
        }
    }

    /// Reports the exact fail-closed reason from the recovery lease, rather
    /// than asking callers to infer it from a user-facing status string. A
    /// lifecycle action may use this to retry only the newer protected
    /// generation; ordinary repository failures must remain terminal.
    func wasDraftRepositorySaveSuperseded(
        editorInstanceID: UUID,
        rootID: JournalRootID?,
        attemptedGeneration: UInt64
    ) -> Bool {
        guard let rootID,
              let block = supersededDraftRecoveryBlocks[editorInstanceID]
        else { return false }
        return block.rootID == rootID
            && block.latestGeneration > attemptedGeneration
    }

    private func consumeRepositoryResolution(
        _ resolution: JournalRepositoryMutationResolution,
        context: ActiveRepositoryContext,
        label: String,
        presentationID: UUID?,
        pendingAdmission: JournalSessionMutationGate.Admission? = nil,
        publishesPresentationOutcome: Bool = true
    ) async {
        guard rootCoordinator.isCurrent(context.rootSession),
              repositorySession?.id == context.repositorySessionID else { return }

        func publishPresentationCompletionIfNeeded() {
            guard publishesPresentationOutcome else { return }
            publishRepositoryMutationCompletion()
        }

        switch resolution {
        case .committed(let changes):
            let didApply = await applyRepositoryChanges(changes)
            noteJournalEntriesWrittenLocally(
                changes.upserts.map(\.locator.storageBasename)
            )
            let projectionReady: Bool
            if didApply {
                projectionReady = true
            } else {
                let reloadOutcome = await reloadEntriesBounded(
                    reason: "repository projection reconciliation",
                    purpose: .externalChange,
                    timeout: .seconds(5)
                )
                if case .committed? = reloadOutcome {
                    projectionReady = true
                } else {
                    projectionReady = false
                }
            }
            if publishesPresentationOutcome, let presentationID {
                if projectionReady {
                    recordJournalMutationState(.succeeded(operationID: presentationID, label: label))
                } else {
                    let message = "The save completed, but Daypost could not refresh its local projection. Reload the journal before editing again."
                    recordJournalMutationState(
                        .recoveryRequired(
                            operationID: presentationID,
                            label: label,
                            message: message
                        )
                    )
                    statusMessage = message
                }
            }
            publishPresentationCompletionIfNeeded()

        case .conflict(let current):
            _ = await applyRepositoryChanges(
                JournalMutationChangeSet(upserts: [current]),
                preservingSelectedDraftFor: current.id
            )
            let message = "This entry changed outside the app. Your draft was preserved."
            if publishesPresentationOutcome, let presentationID {
                journalMutationConflictsByID[presentationID] = current
                recordJournalMutationState(
                    .failed(operationID: presentationID, label: label, message: message)
                )
            }
            statusMessage = message
            publishPresentationCompletionIfNeeded()

        case .pending(let operation):
            if publishesPresentationOutcome, let presentationID {
                recordJournalMutationState(.succeeded(operationID: presentationID, label: label))
            }
            recordJournalMutationState(.pending(operationID: operation.operationID, label: label))
            statusMessage = "\(label) is still being confirmed…"
            if let pendingAdmission {
                await scheduleRepositoryReconciliation(
                    operation,
                    context: context,
                    label: label,
                    admission: pendingAdmission
                )
            }

        case .requiresSnapshot:
            let outcome = await reloadEntriesBounded(
                reason: "completed repository operation reconciliation",
                purpose: .externalChange,
                timeout: .seconds(5)
            )
            if publishesPresentationOutcome, let presentationID {
                switch outcome {
                case .committed?:
                    recordJournalMutationState(.succeeded(operationID: presentationID, label: label))
                default:
                    recordJournalMutationState(
                        .recoveryRequired(
                            operationID: presentationID,
                            label: label,
                            message: "The completed operation needs a journal refresh."
                        )
                    )
                }
            }
            publishPresentationCompletionIfNeeded()

        case .rejected(let rejection):
            let message = Self.repositoryRejectionMessage(rejection)
            if publishesPresentationOutcome, let presentationID {
                recordJournalMutationState(
                    .failed(operationID: presentationID, label: label, message: message)
                )
            }
            statusMessage = message
            // This runs while the failed mutation's admission is still held
            // (a pending one holds it through reconciliation). A writer swap
            // waits for every admission to drain, so awaiting it here timed
            // out after 8 s and left the writer off with no retry behind it.
            if rejection.code == .writerCapabilityChanged {
                scheduleWriterRefreshAfterRejection(entryHoldsOnly: false)
            } else if rejection.code == .branchConflict
                || rejection.code == .canonicalDivergence {
                scheduleWriterRefreshAfterRejection(entryHoldsOnly: true)
            }
            publishPresentationCompletionIfNeeded()

        case .failed(let failure):
            let message = failure.errorDescription ?? "The journal operation failed."
            if publishesPresentationOutcome, let presentationID {
                recordJournalMutationState(
                    .failed(operationID: presentationID, label: label, message: message)
                )
            }
            statusMessage = message
            publishPresentationCompletionIfNeeded()
        }
    }

    private func scheduleWriterRefreshAfterRejection(entryHoldsOnly: Bool) {
        guard !isWriterRefreshAfterRejectionScheduled else { return }
        isWriterRefreshAfterRejectionScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            defer { self.isWriterRefreshAfterRejectionScheduled = false }
            if entryHoldsOnly {
                await self.refreshEntryHoldsAfterRejection()
            } else {
                await self.refreshProductionAccess(resumeDurableIntent: false)
            }
        }
    }

    /// One held entry refused a write; the writer stays valid for every
    /// other entry. Re-read the holds and the fork list (so the resolver can
    /// show it) without swapping the writer session, unless the journal as
    /// a whole is no longer writable.
    private func refreshEntryHoldsAfterRejection() async {
        guard let controller = productionAccessController else { return }
        let now = clock.now()
        if let last = lastEntryHoldRefreshAt,
           now.timeIntervalSince(last) < 30,
           productionAccessSnapshot?.isWritable == true {
            return
        }
        lastEntryHoldRefreshAt = now
        let access = await controller.inspect()
        guard access.isWritable,
              productionAccessSnapshot?.isWritable == true,
              productionMutationServiceDiagnostic == "ready" else {
            await refreshProductionAccess(resumeDurableIntent: false)
            return
        }
        productionAccessSnapshot = access
        await refreshAuthoritativeBranchSnapshot()
    }

    private func scheduleRepositoryReconciliation(
        _ operation: JournalRepositoryOperation,
        context: ActiveRepositoryContext,
        label: String,
        admission: JournalSessionMutationGate.Admission
    ) async {
        guard pendingRepositoryReconciliationTasks[operation.operationID] == nil else {
            mutationAdmissionGate.release(admission)
            return
        }
        let scheduler = scheduler
        pendingRepositoryReconciliationTasks[operation.operationID] = Task { [weak self] in
            defer {
                self?.mutationAdmissionGate.release(admission)
                self?.pendingRepositoryReconciliationTasks.removeValue(
                    forKey: operation.operationID
                )
                self?.pendingRepositoryReconciliationSuppressedTerminalIDs.remove(
                    operation.operationID
                )
            }
            var delayNanoseconds: UInt64 = 250_000_000
            var didReachTerminal = false
            while !Task.isCancelled {
                do {
                    try await scheduler.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    break
                }
                guard let self,
                      self.rootCoordinator.isCurrent(context.rootSession),
                      self.repositorySession?.id == context.repositorySessionID
                else { break }
                let resolution = await context.mutations.reconcile(operation)
                if case .pending = resolution {
                    delayNanoseconds = min(delayNanoseconds * 2, 30_000_000_000)
                    continue
                }
                didReachTerminal = true
                await self.consumeRepositoryResolution(
                    resolution,
                    context: context,
                    label: label,
                    presentationID: operation.operationID
                )
                break
            }
            if !didReachTerminal,
               let self,
               !self.pendingRepositoryReconciliationSuppressedTerminalIDs.contains(
                operation.operationID
               ) {
                self.publishSuspendedPendingRepositoryOperation(
                    operationID: operation.operationID,
                    label: label
                )
            }
        }
    }

    private func publishRepositoryMutationCompletion() {
        if repositoryMutationCompletionGeneration < UInt64.max {
            repositoryMutationCompletionGeneration += 1
        }
        scheduleFirstInstallDraftPromotionIfNeeded()
        scheduleTimelineCatalogPublication()
        noteJournalLocalWrite()
    }

    private func scheduleTimelineCatalogPublication() {
        guard JournalStore.isAppICloudContainerRoot(store.rootURL),
              let timelineCatalogPublisher,
              // The catalog carries titles and previews into every device of
              // the signed-in account; never publish another account's rows.
              journalStateMatchesSignedInICloudAccount
        else { return }
        let state = streamedStateForPersistence()
        let snapshot = JournalSnapshot(
            active: state.active,
            trash: state.trash,
            issues: state.issues
        )
        Task {
            await timelineCatalogPublisher.submit(snapshot)
        }
    }

    private func publishSuspendedPendingRepositoryOperation(
        operationID: UUID,
        label: String
    ) {
        guard case .pending? = journalMutationStatesByID[operationID] else {
            return
        }
        let message = "\(label) confirmation was paused. Reopen or reload this journal to recover its terminal status."
        recordJournalMutationState(
            .recoveryRequired(
                operationID: operationID,
                label: label,
                message: message
            )
        )
        statusMessage = message
        publishRepositoryMutationCompletion()
    }

    private func cancelPendingRepositoryReconciliations() {
        let operationIDs = Set(
            pendingRepositoryReconciliationTasks.keys
        )
        pendingRepositoryReconciliationSuppressedTerminalIDs
            .formUnion(operationIDs)
        pendingRepositoryReconciliationDeferredTerminalIDs
            .formUnion(operationIDs)
        pendingRepositoryReconciliationTasks.values.forEach { $0.cancel() }
    }

    private func publishDeferredPendingRepositoryOperationsIfReopened(
        expectedRootSession: JournalRootSessionIdentity?,
        expectedRepositorySession: JournalRepositorySessionID?
    ) {
        guard let expectedRootSession,
              let expectedRepositorySession
        else { return }
        let gate = mutationAdmissionGate.snapshot()
        guard JournalPendingReconciliationRootTransitionFence.disposition(
            expectedRootSession: expectedRootSession,
            currentRootSession: rootCoordinator.snapshot().currentSession,
            expectedRepositorySession: expectedRepositorySession,
            currentRepositorySession: repositorySession?.id,
            admissionGateSession: gate.session,
            admissionIsOpen: gate.isOpen
        ) == .recover else { return }
        let operationIDs = pendingRepositoryReconciliationDeferredTerminalIDs
            .sorted { $0.uuidString < $1.uuidString }
        pendingRepositoryReconciliationDeferredTerminalIDs
            .subtract(operationIDs)
        for operationID in operationIDs {
            guard case .pending(_, let label)? =
                    journalMutationStatesByID[operationID]
            else { continue }
            publishSuspendedPendingRepositoryOperation(
                operationID: operationID,
                label: label
            )
        }
    }

    private func discardDeferredPendingRepositoryOperations() {
        pendingRepositoryReconciliationDeferredTerminalIDs.removeAll()
    }

    @discardableResult
    private func applyRepositoryChanges(
        _ changes: JournalMutationChangeSet,
        preservingSelectedDraftFor preservedDraftID: EntryID? = nil,
        isICloudReceive: Bool = false
    ) async -> Bool {
        let previousState = versionedState
        let selectedLogicalID = previousState.logicalID(storageID: selectedEntry.id)
        let selectedLogicalIDs = Set(selectedEntryIDs.compactMap {
            previousState.logicalID(storageID: $0)
        })
        let anchorLogicalID = selectionAnchorEntryID.flatMap {
            previousState.logicalID(storageID: $0)
        }

        var searchRemovals: Set<String> = []
        for entryID in changes.deletions {
            if let previous = previousState.entry(logicalID: entryID) {
                searchRemovals.insert(previous.locator.storageBasename)
            }
        }
        for changed in changes.upserts {
            if let previous = previousState.entry(logicalID: changed.id),
               previous.locator.storageBasename != changed.locator.storageBasename {
                searchRemovals.insert(previous.locator.storageBasename)
            }
            if changed.entry.sidecar.isTrashed {
                searchRemovals.insert(changed.locator.storageBasename)
            }
        }

        guard versionedState.apply(changes) else {
            // VersionedJournalState validates on a copy. Until the full change
            // set is accepted, do not publish entry/selection/search effects.
            return false
        }
        let changedStorageIDs = Set(changes.upserts.map(\.locator.storageBasename))
        #if os(macOS)
        // This Mac wrote these files itself; only other devices' changes
        // should trigger a reload.
        if let stamps = macAppliedEntryTreeStamps {
            macAppliedEntryTreeStamps = store.entryTreeStamps(
                stamps,
                refreshingStorageIDs: changedStorageIDs.union(searchRemovals)
            )
        }
        #endif
        let selectedLogicalEntryChanged = selectedLogicalID.map { logicalID in
            changes.deletions.contains(logicalID)
                || changes.upserts.contains(where: { $0.id == logicalID })
        } ?? false
        timelineCatalogPendingStorageIDs.subtract(changedStorageIDs)
        let vacatedStorageIDs = Set(
            (changes.deletions + changes.upserts.map(\.id)).compactMap {
                previousState.entry(logicalID: $0)?.locator.storageBasename
            }
        )
        // Read back from iCloud or written by this device: either way the
        // row is no longer only a cached guess.
        unverifiedRetainedStartupStorageIDs.subtract(
            changedStorageIDs.union(vacatedStorageIDs)
        )
        if !isICloudReceive {
            let locallyChangedStorageIDs = changedStorageIDs
                .union(vacatedStorageIDs)
            localRepositoryCommitSequence &+= 1
            for storageID in locallyChangedStorageIDs {
                localCommitSequenceByStorageID[storageID] =
                    localRepositoryCommitSequence
            }
            iCloudEntryHydrationCoordinator?.noteLocalChanges(
                storageIDs: locallyChangedStorageIDs
            )
        }
        let presentedCollections = collectionsIncludingTimelineCatalog(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            )
        )
        entries = presentedCollections.active
        trashEntries = presentedCollections.trash

        let visibleVersionedEntries = isShowingTrash ? versionedState.trash : versionedState.active
        let visibleLogicalIDs = Set(visibleVersionedEntries.map(\.id))
        let nextSelectedEntryIDs: Set<String> = Set(
            selectedLogicalIDs.compactMap { logicalID -> String? in
            guard visibleLogicalIDs.contains(logicalID) else { return nil }
            return versionedState.entry(logicalID: logicalID)?.locator.storageBasename
            }
        )
        if nextSelectedEntryIDs != selectedEntryIDs {
            selectedEntryIDs = nextSelectedEntryIDs
        }
        let nextSelectionAnchorEntryID: String? = anchorLogicalID.flatMap {
            logicalID -> String? in
            guard visibleLogicalIDs.contains(logicalID) else { return nil }
            return versionedState.entry(logicalID: logicalID)?.locator.storageBasename
        }
        if nextSelectionAnchorEntryID != selectionAnchorEntryID {
            selectionAnchorEntryID = nextSelectionAnchorEntryID
        }

        if let selectedLogicalID,
           visibleLogicalIDs.contains(selectedLogicalID),
           let latest = versionedState.entry(logicalID: selectedLogicalID) {
            if selectedLogicalEntryChanged,
               preservedDraftID != selectedLogicalID {
                if selectedEntry != latest.entry {
                    selectedEntry = latest.entry
                }
                if !isShowingTodayMemories, selectedDate != latest.entry.date {
                    selectedDate = latest.entry.date
                }
                if dayMedia != latest.entry.sidecar.mediaRefs {
                    dayMedia = latest.entry.sidecar.mediaRefs
                }
            }
            if selectedEntryIDs.isEmpty {
                selectedEntryIDs = [latest.locator.storageBasename]
                selectionAnchorEntryID = latest.locator.storageBasename
            }
        } else if selectedLogicalID != nil {
            let replacement = visibleVersionedEntries.first(where: {
                Calendar.current.isDate($0.entry.date, inSameDayAs: selectedDate)
            }) ?? visibleVersionedEntries.first
            if let replacement {
                selectedEntry = replacement.entry
                selectedDate = replacement.entry.date
                selectedEntryIDs = [replacement.locator.storageBasename]
                selectionAnchorEntryID = replacement.locator.storageBasename
                dayMedia = replacement.entry.sidecar.mediaRefs
            } else {
                selectedEntry = JournalEntry(date: selectedDate)
                clearEntrySelection()
                dayMedia = []
            }
        } else if let hydratedSelection = changes.upserts.first(where: {
            $0.locator.storageBasename == selectedEntry.id
        }) {
            selectedEntry = hydratedSelection.entry
            selectedDate = hydratedSelection.entry.date
            selectedEntryIDs = [hydratedSelection.locator.storageBasename]
            selectionAnchorEntryID = hydratedSelection.locator.storageBasename
            dayMedia = hydratedSelection.entry.sidecar.mediaRefs
            statusMessage = "\(hydratedSelection.entry.dateString): ready"
        }

        let activeUpserts = changes.upserts
            .filter { !$0.entry.sidecar.isTrashed }
            .map(\.entry)
        let frozenSearchRemovals = searchRemovals.sorted()
        let cache = searchCache
        if cache != nil, !frozenSearchRemovals.isEmpty || !activeUpserts.isEmpty,
           let owner = currentSearchCacheOwner {
            // One transaction per streamed batch, not per entry.
            try? await runSearchCacheMutation("Updating search index") {
                try cache?.apply(
                    upserts: activeUpserts,
                    removals: frozenSearchRemovals,
                    owner: owner
                )
            }
            scheduleSearchQueryIfNeeded()
        }
        return true
    }

    private static func repositoryRejectionMessage(_ rejection: RepositoryRejection) -> String {
        switch rejection.code {
        case .permissionDenied:
            return "Daypost does not have permission to write this journal."
        case .writerCapabilityChanged:
            return "Journal writer approval changed. Reopen and reapprove this journal before saving."
        case .branchConflict:
            return "This entry was edited on two devices. Pick a version in Settings; your edit stays on this device."
        case .canonicalDivergence:
            return "This entry's files changed outside Daypost. Your edit stays on this device."
        case .entryNotFound:
            return "The entry is no longer available. Refresh the journal and try again."
        case .rootIdentityChanged:
            return "The journal folder changed. Reopen it before saving."
        case .temporarilyUnavailable, .recoveryRequired:
            return "The journal is temporarily unavailable. Daypost will not overwrite it."
        case .cancelled:
            return "The journal operation was cancelled."
        case .unsupportedSchema:
            return "This journal was written by an unsupported newer format."
        case .invalidCommand, .operationIDPayloadMismatch:
            return "The journal rejected an invalid operation."
        }
    }

    private func canLeaveCurrentEditorDraft() -> Bool {
        guard !hasUnsavedEditorDraft else {
            statusMessage = "Save or resolve the current draft before leaving this entry."
            return false
        }
        return true
    }

    func selectTimelineEntry(_ entry: JournalEntry, extendingRange: Bool = false) async {
        guard canLeaveCurrentEditorDraft() else { return }
        guard !requestTimelinePlaceholderDownload(entry) else { return }
        if extendingRange {
            extendEntrySelection(to: entry, visibleEntries: filteredEntries)
        } else {
            replaceEntrySelection(with: entry)
        }
        if isShowingTodayMemories {
            await selectMemoryEntry(entry, anchorDate: selectedDate, preserveListSelection: true)
            return
        }
        await select(entry: entry, refreshMedia: true, preserveListSelection: true)
    }

    func selectTrashTimelineEntry(_ entry: JournalEntry, extendingRange: Bool = false) async {
        guard canLeaveCurrentEditorDraft() else { return }
        guard !requestTimelinePlaceholderDownload(entry) else { return }
        if extendingRange {
            extendEntrySelection(to: entry, visibleEntries: filteredTrashEntries)
        } else {
            replaceEntrySelection(with: entry)
        }
        await selectTrashEntry(entry: entry, preserveListSelection: true)
    }

    func select(date: Date, refreshMedia: Bool = true) async {
        guard canLeaveCurrentEditorDraft() else { return }
        await loadFirstInstallDraftsIfNeeded()
        let targetDate = Calendar.current.startOfDay(for: date)
        let fingerprint = Self.currentICloudIdentityFingerprint()
        if let localDraft = firstInstallDrafts.first(where: {
            isReopenableFirstInstallDraft($0, currentFingerprint: fingerprint)
                && Calendar.current.isDate($0.date, inSameDayAs: targetDate)
        }) {
            selectFirstInstallDraft(localDraft)
            return
        }
        let hasCanonicalEntry = versionedState.active.contains {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        }
        if !hasCanonicalEntry,
           let placeholder = entries.first(where: {
               Calendar.current.isDate($0.date, inSameDayAs: targetDate)
                   && isTimelinePlaceholder($0)
           }), requestTimelinePlaceholderDownload(placeholder) {
            return
        }
        let selectionToken = beginSelectionTransaction()
        isShowingTrash = false
        isShowingTodayMemories = false
        clearEntrySelection()
        selectedDate = targetDate
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        statusMessage = "Loading \(DateFormatting.dayString(from: targetDate))..."
        let entry = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        })?.entry ?? JournalEntry(date: targetDate)
        guard selectionGeneration == selectionToken,
              Calendar.current.isDate(selectedDate, inSameDayAs: targetDate)
        else { return }
        selectedEntry = entry
        replaceEntrySelection(with: entry)
        dayMedia = entry.sidecar.mediaRefs
        statusMessage = entry.sidecar.mediaRefs.isEmpty
            ? "\(entry.dateString): ready"
            : selectedMediaHydrationLine
        isLoadingDayMedia = false
        mediaRefreshTask = nil
        if refreshMedia {
            refreshMediaInBackgroundIfNeeded(for: targetDate, entryID: entry.id, force: true)
        }
    }

    func select(entry: JournalEntry, refreshMedia: Bool = true, preserveListSelection: Bool = false) async {
        guard canLeaveCurrentEditorDraft() else { return }
        await loadFirstInstallDraftsIfNeeded()
        if firstInstallDrafts.contains(where: {
            !$0.isTrashed && $0.entryID.description == entry.id
        }), let promotionTask = firstInstallDraftPromotionTask {
            // A row can be tapped immediately after Done, while the released
            // local-first draft is becoming its canonical entry. Wait for
            // that exact promotion task before mounting an editor so a newer
            // save cannot race the in-flight create and become a conflict
            // copy under a different logical ID.
            await promotionTask.value
        }
        if let localDraft = firstInstallDrafts.first(where: {
            !$0.isTrashed && $0.entryID.description == entry.id
        }) {
            selectFirstInstallDraft(
                localDraft,
                preserveListSelection: preserveListSelection
            )
            return
        }
        let resolvedEntry = entry.sidecar.logicalEntryID.flatMap {
            versionedState.entry(logicalID: $0)?.entry
        } ?? entry
        guard !requestTimelinePlaceholderDownload(resolvedEntry) else { return }
        let selectionToken = beginSelectionTransaction()
        isShowingTrash = false
        isShowingTodayMemories = false
        if !preserveListSelection {
            replaceEntrySelection(with: resolvedEntry)
        }
        selectedDate = Calendar.current.startOfDay(for: resolvedEntry.date)
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        let entryID = resolvedEntry.id
        statusMessage = "Loading \(resolvedEntry.dateString)..."
        guard let loadedEntry = versionedState.entry(storageID: entryID)?.entry else {
            guard timelineCatalogPendingStorageIDs.contains(entryID) else {
                statusMessage = "The entry is no longer available."
                return
            }
            requestTimelinePlaceholderDownload(entry)
            return
        }
        guard selectionGeneration == selectionToken else { return }
        selectedEntry = loadedEntry
        if !preserveListSelection {
            replaceEntrySelection(with: loadedEntry)
        }
        selectedDate = loadedEntry.date
        dayMedia = loadedEntry.sidecar.mediaRefs
        statusMessage = loadedEntry.sidecar.mediaRefs.isEmpty
            ? "\(loadedEntry.dateString): ready"
            : selectedMediaHydrationLine
        if refreshMedia {
            refreshMediaInBackgroundIfNeeded(for: loadedEntry.date, entryID: loadedEntry.id, force: true)
        }
    }

    func openTodayEntry() async -> Bool {
        let today = Calendar.current.startOfDay(for: clock.now())
        #if os(iOS)
        // Prompts and Open Today share this entry point. On a true first
        // install the canonical iCloud root may not exist yet, so route
        // through the same protected local-draft path as the + action instead
        // of mounting an ephemeral JournalEntry that cannot survive relaunch.
        if isOfficialICloudJournalUnavailable {
            return await createOrOpenEntry(on: today)
        }
        #endif
        await select(date: today)
        return !isShowingTrash
            && !isShowingTodayMemories
            && Calendar.current.isDate(selectedDate, inSameDayAs: today)
    }

    func refreshForegroundSelectedDayMedia() async {
        guard didStart,
              !isLoadingEntries,
              !needsJournalFolderSetup,
              !isShowingTrash,
              !isShowingTodayMemories
        else { return }
        #if os(iOS)
        if isOfficialICloudJournalUnavailable {
            let selectedEntryCanOwnMedia = isEditingFirstInstallDraft
                || firstInstallDrafts.contains(where: {
                    $0.entryID.description == selectedEntry.id
                })
            guard selectedEntryCanOwnMedia else { return }
            refreshMediaInBackgroundIfNeeded(
                for: selectedDate,
                entryID: selectedEntry.id,
                force: true
            )
            return
        }
        #endif

        let selectedLogicalID = versionedState.logicalID(
            storageID: selectedEntry.id
        )
        await reloadAll()
        guard rootCoordinator.snapshot().currentSession != nil else { return }
        if let selectedLogicalID {
            guard versionedState.logicalID(storageID: selectedEntry.id)
                    == selectedLogicalID else { return }
        }
        guard selectedEntry.dateString
                == DateFormatting.dayString(from: selectedDate) else { return }
        refreshMediaInBackgroundIfNeeded(
            for: selectedDate,
            entryID: selectedEntry.id,
            force: true
        )
    }

    func openTodayMemories() async {
        guard canLeaveCurrentEditorDraft() else { return }
        _ = beginSelectionTransaction()
        let today = Calendar.current.startOfDay(for: clock.now())
        showTodayMemoriesState(anchorDate: today)
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        selectedDate = today

        let memories = onThisDayEntries(for: today)
        guard let entry = memories.first else {
            selectedEntry = JournalEntry(date: today)
            clearEntrySelection()
            dayMedia = []
            statusMessage = "No On This Day memories for today"
            return
        }

        await selectMemoryEntry(entry, anchorDate: today)
        guard isExactSelectedEntryReadyToOpen(
            entry,
            expectsTrashed: false
        ) else { return }
        statusMessage = "Today: \(memories.count) On This Day"
    }

    func openOnThisDayMemories(for date: Date) async {
        guard canLeaveCurrentEditorDraft() else { return }
        _ = beginSelectionTransaction()
        let anchorDate = Calendar.current.startOfDay(for: date)
        showTodayMemoriesState(anchorDate: anchorDate)
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        selectedDate = anchorDate

        let memories = onThisDayEntries(for: anchorDate)
        guard let entry = memories.first else {
            selectedEntry = JournalEntry(date: anchorDate)
            clearEntrySelection()
            dayMedia = []
            statusMessage = "No On This Day memories for \(DateFormatting.dayString(from: anchorDate))"
            return
        }

        await selectMemoryEntry(entry, anchorDate: anchorDate)
        guard isExactSelectedEntryReadyToOpen(
            entry,
            expectsTrashed: false
        ) else { return }
        statusMessage = "\(DateFormatting.dayString(from: anchorDate)): \(memories.count) On This Day"
    }

    func selectMemoryEntry(_ entry: JournalEntry, anchorDate: Date, preserveListSelection: Bool = false) async {
        guard canLeaveCurrentEditorDraft() else { return }
        guard !requestTimelinePlaceholderDownload(entry) else { return }
        let selectionToken = beginSelectionTransaction()
        updateEntriesFeatureState { $0.reduce(.prepareForMemories) }
        if !preserveListSelection {
            replaceEntrySelection(with: entry)
        }
        let normalizedAnchorDate = Calendar.current.startOfDay(for: anchorDate)
        updateMemoriesFeatureState {
            $0.reduce(.select(entryID: entry.id, anchorDate: normalizedAnchorDate))
        }
        selectedDate = normalizedAnchorDate
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        let entryID = entry.id
        statusMessage = "Loading On This Day..."
        guard let loadedEntry = versionedState.entry(storageID: entryID)?.entry else {
            statusMessage = "The entry is no longer available."
            return
        }
        guard selectionGeneration == selectionToken else { return }
        selectedEntry = loadedEntry
        if !preserveListSelection {
            replaceEntrySelection(with: loadedEntry)
        }
        selectedDate = normalizedAnchorDate
        dayMedia = loadedEntry.sidecar.mediaRefs
        statusMessage = loadedEntry.sidecar.mediaRefs.isEmpty
            ? "On This Day: \(loadedEntry.dateString)"
            : selectedMediaHydrationLine
        refreshMediaInBackgroundIfNeeded(for: loadedEntry.date, entryID: loadedEntry.id, force: true)
    }

    private func loadFirstInstallDraftsIfNeeded() async {
        guard !didLoadFirstInstallDrafts else { return }
        didLoadFirstInstallDrafts = true
        #if os(iOS)
        let store = firstInstallDraftStore
        let records = await Task.detached(priority: .userInitiated) {
            try? store.loadAll()
        }.value
        guard let records else {
            statusMessage = "Local offline draft recovery is unavailable."
            return
        }
        firstInstallDrafts = records
        scheduleFirstInstallDraftCloudReconciliation()
        Task { @MainActor [weak self] in
            await self?.pruneAbandonedFirstInstallDrafts()
        }
        #endif
    }

    /// Mirrors app-local first-install drafts into a non-canonical, per-install
    /// iCloud publisher and imports publishers left by an earlier installation.
    /// Canonical entries remain protected by production writer activation; the
    /// staging inbox exists solely so deleting/reinstalling the app cannot erase
    /// the only copy of a draft that was waiting for that activation.
    private func scheduleFirstInstallDraftCloudReconciliation(
        rerunsIfBusy: Bool = true
    ) {
        #if os(iOS)
        guard firstInstallDraftCloudReconciliationTask == nil else {
            // Metadata notifications (including upload progress of this
            // device's own copy) are left to the run's remaining passes, and
            // the run's own draft updates must not queue another run.
            if rerunsIfBusy, !isApplyingFirstInstallDraftCloudReconciliation {
                firstInstallDraftCloudReconciliationNeedsRerun = true
            }
            return
        }
        guard didLoadFirstInstallDrafts,
              JournalStore.isAppICloudContainerRoot(store.rootURL),
              let identity = appInstallIdentity,
              let fingerprint = Self.currentICloudIdentityFingerprint(),
              let cloudStore = try? JournalFirstInstallDraftCloudStore(
                rootURL: store.rootURL,
                publisherIdentityDigest: identity.deviceIdentityDigest
              )
        else { return }
        let expectedRootURL = store.rootURL.standardizedFileURL
        let localStore = firstInstallDraftStore
        let scheduler = scheduler
        firstInstallDraftCloudReconciliationNeedsRerun = false
        firstInstallDraftCloudReconciliationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let delays: [UInt64] = [0, 1, 3, 8, 20]
            var recoveredEntryIDs: Set<EntryID> = []
            for delay in delays {
                if delay > 0 {
                    try? await scheduler.sleep(
                        nanoseconds: delay * 1_000_000_000
                    )
                }
                guard !Task.isCancelled,
                      self.store.rootURL.standardizedFileURL == expectedRootURL,
                      Self.currentICloudIdentityFingerprint() == fingerprint
                else { break }
                let before = Dictionary(
                    uniqueKeysWithValues: self.firstInstallDrafts.map {
                        ($0.entryID, $0.generation)
                    }
                )
                let publishes = !self.isCapturingProductionBackup
                self.firstInstallDraftCloudPublishDeferred = !publishes
                let result = await Task.detached(priority: .utility) {
                    cloudStore.requestDownloads()
                    let recovered = (try? cloudStore.loadAvailableRecords(
                        iCloudIdentityFingerprint: fingerprint
                    )) ?? []
                    for record in recovered {
                        _ = try? localStore.save(record)
                    }
                    let merged = (try? localStore.loadAll()) ?? []
                    let publishable = merged.filter {
                        $0.iCloudIdentityFingerprint == fingerprint
                    }
                    let publishedGenerations: [EntryID: UInt64]?
                    let protectedGenerations: [EntryID: UInt64]
                    do {
                        guard publishes else { throw CancellationError() }
                        try cloudStore.publish(
                            records: publishable,
                            iCloudIdentityFingerprint: fingerprint
                        )
                        let generations = Dictionary(
                            uniqueKeysWithValues: publishable.map {
                                ($0.entryID, $0.generation)
                            }
                        )
                        publishedGenerations = generations
                        // A local write into the ubiquity container is not a
                        // backup yet. Count the copy only once iCloud reports
                        // the publisher file uploaded; the safety monitor
                        // re-checks it later.
                        protectedGenerations = cloudStore.isPublisherUploaded()
                            ? generations
                            : [:]
                    } catch {
                        publishedGenerations = nil
                        protectedGenerations = [:]
                    }
                    return (
                        merged,
                        recovered,
                        protectedGenerations,
                        publishedGenerations
                    )
                }.value
                guard !Task.isCancelled,
                      self.store.rootURL.standardizedFileURL == expectedRootURL
                else { break }
                for record in result.1
                    where (before[record.entryID] ?? 0) < record.generation {
                    recoveredEntryIDs.insert(record.entryID)
                }
                if let published = result.3 {
                    self.lastPublishedFirstInstallDraftGenerations = published
                }
                // An editor save can land while this pass is off the main
                // actor; its newer generation must survive the older disk read.
                let mergedDrafts = JournalFirstInstallDraftStore.merging(
                    result.0,
                    into: self.firstInstallDrafts
                )
                if self.firstInstallDrafts != mergedDrafts {
                    self.isApplyingFirstInstallDraftCloudReconciliation = true
                    self.firstInstallDrafts = mergedDrafts
                    self.isApplyingFirstInstallDraftCloudReconciliation = false
                }
                for (entryID, generation) in result.2 {
                    self.firstInstallDraftCloudProtectionGenerationByEntryID[
                        entryID
                    ] = max(
                        self.firstInstallDraftCloudProtectionGenerationByEntryID[
                            entryID
                        ] ?? 0,
                        generation
                    )
                }
                if let selectedID = self.selectedFirstInstallDraftID,
                   let protectedGeneration = result.2[selectedID],
                   let selectedRecord = self.firstInstallDraftRecord(
                    entryID: selectedID
                   ), protectedGeneration >= selectedRecord.generation {
                    self.statusMessage = "Draft recovery copy saved to iCloud"
                }
                self.scheduleFirstInstallDraftPromotionIfNeeded()
            }
            self.firstInstallDraftCloudReconciliationTask = nil
            if !recoveredEntryIDs.isEmpty {
                self.statusMessage = recoveredEntryIDs.count == 1
                    ? "Restored an unsynced draft from iCloud"
                    : "Restored \(recoveredEntryIDs.count) unsynced drafts from iCloud"
            }
            guard !Task.isCancelled else { return }
            if self.firstInstallDraftCloudReconciliationNeedsRerun
                || (self.firstInstallDraftCloudPublishDeferred
                    && !self.isCapturingProductionBackup) {
                self.scheduleFirstInstallDraftCloudReconciliation()
            }
        }
        #endif
    }

    /// A recovery copy written earlier may have finished uploading since the
    /// last pass. Re-check the publisher without rewriting it, so a draft is
    /// reported protected only after iCloud actually has its copy.
    private func refreshFirstInstallDraftCloudUploadState() async {
        #if os(iOS)
        let published = lastPublishedFirstInstallDraftGenerations
        guard !published.isEmpty,
              published.contains(where: { entryID, generation in
                  (firstInstallDraftCloudProtectionGenerationByEntryID[entryID]
                      ?? 0) < generation
              }),
              JournalStore.isAppICloudContainerRoot(store.rootURL),
              let identity = appInstallIdentity,
              let cloudStore = try? JournalFirstInstallDraftCloudStore(
                rootURL: store.rootURL,
                publisherIdentityDigest: identity.deviceIdentityDigest
              )
        else { return }
        let expectedRootURL = store.rootURL.standardizedFileURL
        let uploaded = await Task.detached(priority: .utility) {
            cloudStore.isPublisherUploaded()
        }.value
        guard uploaded,
              store.rootURL.standardizedFileURL == expectedRootURL,
              published == lastPublishedFirstInstallDraftGenerations
        else { return }
        for (entryID, generation) in published {
            firstInstallDraftCloudProtectionGenerationByEntryID[entryID] = max(
                firstInstallDraftCloudProtectionGenerationByEntryID[entryID] ?? 0,
                generation
            )
        }
        #endif
    }

    /// Captures the recovery backup with this device's recovery-copy
    /// publishing paused (a replace inside the root during the capture fails
    /// it with `sourceChanged`), then publishes whatever waited.
    private func createProductionBackupPausingDraftPublishing(
        provider: JournalVerifiedProductionBackupProvider,
        requirement: JournalProductionBackupRequirement
    ) async throws {
        isCapturingProductionBackup = true
        defer {
            isCapturingProductionBackup = false
            if firstInstallDraftCloudPublishDeferred {
                scheduleFirstInstallDraftCloudReconciliation()
            }
        }
        _ = try await provider.createBackup(for: requirement)
    }

    private func recordFirstInstallDraftCloudRemoval(
        _ record: JournalFirstInstallDraftRecord
    ) async -> Bool {
        #if os(iOS)
        if let reconciliation = firstInstallDraftCloudReconciliationTask {
            reconciliation.cancel()
            await reconciliation.value
            firstInstallDraftCloudReconciliationTask = nil
        }
        guard JournalStore.isAppICloudContainerRoot(store.rootURL),
              let identity = appInstallIdentity,
              let fingerprint = record.iCloudIdentityFingerprint
                ?? Self.currentICloudIdentityFingerprint(),
              let cloudStore = try? JournalFirstInstallDraftCloudStore(
                rootURL: store.rootURL,
                publisherIdentityDigest: identity.deviceIdentityDigest
              )
        else {
            // An unbound local draft could never have been published to the
            // account-scoped inbox, so local removal is sufficient.
            return true
        }
        let recorded = await Task.detached(priority: .utility) {
            do {
                try cloudStore.recordRemoval(
                    entryID: record.entryID,
                    throughGeneration: record.generation,
                    iCloudIdentityFingerprint: fingerprint
                )
                return true
            } catch {
                return false
            }
        }.value
        if recorded {
            firstInstallDraftCloudProtectionGenerationByEntryID.removeValue(
                forKey: record.entryID
            )
        }
        return recorded
        #else
        return true
        #endif
    }

    /// Build 64 could finish a canonical create and then replace the entire
    /// in-memory timeline with an older File Provider snapshot. If that happened
    /// while an editor recovery checkpoint still existed, the entry looked as if
    /// it had disappeared even though its text remained app-local. Import the
    /// newest non-clean checkpoint for each missing logical entry into the
    /// durable local-first store. `save` cannot overwrite a newer local-first
    /// generation created concurrently by the editor.
    ///
    /// On the streaming iCloud root the projection starts empty and fills as
    /// pairs download, so "not in the projection" means "missing" only once
    /// the entry index and the catalog (or the whole hydration) have been
    /// read; earlier, old checkpoints would turn into duplicate drafts. Once
    /// a checkpoint's text is in the draft store, the checkpoint is removed
    /// so a later promotion cannot import it a second time.
    private func scheduleMissingEntryRecoveryImportIfNeeded() {
        #if os(iOS)
        guard let expectedRootID = journalRepositoryRootID,
              !isImportingMissingEntryRecovery else { return }
        if Self.shouldStreamICloudEntries(from: store.rootURL) {
            let isHydrationComplete = iCloudTextHydrationTotal > 0
                && iCloudTextHydrationCompleted >= iCloudTextHydrationTotal
            let isInventoryEmpty = iCloudActiveInventoryStorageIDs.isEmpty
                && iCloudTrashInventoryStorageIDs.isEmpty
            guard didReceiveCompleteICloudInventory,
                  hasLoadedTimelineCatalog || isHydrationComplete || isInventoryEmpty
            else { return }
        }
        var knownEntryIDs = Set(
            (versionedState.active + versionedState.trash).map(\.id)
        )
        knownEntryIDs.formUnion(timelineCatalogEntriesByStorageID.values.map(\.id))
        for storageID in iCloudActiveInventoryStorageIDs
            .union(iCloudTrashInventoryStorageIDs)
            .union(timelineCatalogPendingStorageIDs) {
            if let entryID = try? EntryID.legacyCompatible(
                storageBasename: storageID
            ) {
                knownEntryIDs.insert(entryID)
            }
        }
        let existingLocalEntryIDs = Set(firstInstallDrafts.map(\.entryID))
        var newestByEntryID: [EntryID: JournalDraftRecoveryRecord] = [:]
        for record in draftRecoveryRecords {
            guard record.rootID == expectedRootID,
                  !record.marksCleanBaseline,
                  let entryID = record.entryID,
                  !knownEntryIDs.contains(entryID),
                  !existingLocalEntryIDs.contains(entryID),
                  !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !record.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            if let current = newestByEntryID[entryID],
               current.updatedAt > record.updatedAt
                || (current.updatedAt == record.updatedAt
                    && current.generation >= record.generation) {
                continue
            }
            newestByEntryID[entryID] = record
        }
        let candidates = Array(newestByEntryID.values)
        guard !candidates.isEmpty else { return }

        let store = firstInstallDraftStore
        let identityFingerprint = Self.currentICloudIdentityFingerprint()
        isImportingMissingEntryRecovery = true
        Task { @MainActor [weak self] in
            let result = await Task.detached(priority: .utility) {
                var imported: [JournalDraftRecoveryRecord] = []
                for candidate in candidates {
                    guard let entryID = candidate.entryID else { continue }
                    let localRecord = JournalFirstInstallDraftRecord(
                        entryID: entryID,
                        generation: 1,
                        date: candidate.date,
                        title: candidate.title,
                        body: candidate.body,
                        iCloudIdentityFingerprint: identityFingerprint,
                        updatedAt: candidate.updatedAt
                    )
                    switch try? store.save(localRecord) {
                    case .saved?, .unchanged?:
                        imported.append(candidate)
                    case .ignoredStale?, nil:
                        break
                    }
                }
                return (try? store.loadAll(), imported)
            }.value
            guard let self else { return }
            self.isImportingMissingEntryRecovery = false
            guard self.journalRepositoryRootID == expectedRootID,
                  let records = result.0 else { return }
            self.firstInstallDrafts = JournalFirstInstallDraftStore.merging(
                records,
                into: self.firstInstallDrafts
            )
            // The exact text now lives in the durable draft store (and its
            // iCloud recovery copy); keeping the checkpoint too would let it
            // be imported again after that draft is promoted.
            for candidate in result.1 {
                _ = await self.removeDraftRecoveryRecord(
                    editorInstanceID: candidate.editorInstanceID,
                    throughGeneration: candidate.generation,
                    expectedRootID: candidate.rootID
                )
            }
            self.scheduleFirstInstallDraftPromotionIfNeeded()
        }
        #endif
    }

    private func firstInstallDraftEntry(
        _ record: JournalFirstInstallDraftRecord
    ) -> JournalEntry {
        let dateString = DateFormatting.dayString(from: record.date)
        let sidecar = JournalSidecar(
            entryID: record.entryID.description,
            date: dateString,
            title: record.title,
            pinnedMedia: record.pinnedMedia,
            hiddenMedia: record.hiddenMedia,
            mediaRefs: record.mediaRefs,
            isTrashed: record.isTrashed,
            createdAt: record.createdAt,
            updatedAt: record.updatedAt,
            logicalEntryID: record.entryID
        )
        return JournalEntry(
            date: record.date,
            body: record.body,
            sidecar: sidecar,
            entryID: record.entryID.description
        )
    }

    func firstInstallDraftRecord(
        entryID: EntryID
    ) -> JournalFirstInstallDraftRecord? {
        firstInstallDrafts.first { $0.entryID == entryID }
    }

    func isFirstInstallDraft(entryID: EntryID) -> Bool {
        firstInstallDrafts.contains { $0.entryID == entryID }
    }

    func isFirstInstallDraftProtectedInICloud(entryID: EntryID) -> Bool {
        guard let record = firstInstallDraftRecord(entryID: entryID) else {
            return false
        }
        return (firstInstallDraftCloudProtectionGenerationByEntryID[entryID]
            ?? 0) >= record.generation
    }

    func isFirstInstallDraftEntry(_ entry: JournalEntry) -> Bool {
        firstInstallDrafts.contains { $0.entryID.description == entry.id }
    }

    @discardableResult
    func saveFirstInstallDraft(
        entryID: EntryID,
        date: Date,
        title: String? = nil,
        body: String? = nil,
        pinnedMedia: [MediaRef]? = nil,
        hiddenMedia: [MediaRef]? = nil,
        mediaRefs: [MediaRef]? = nil
    ) async -> JournalFirstInstallDraftRecord? {
        await loadFirstInstallDraftsIfNeeded()
        await waitForMountedFirstInstallDraftPromotion(entryID: entryID)
        let store = firstInstallDraftStore
        let normalizedDate = Calendar.current.startOfDay(for: date)
        let identityFingerprint = Self.currentICloudIdentityFingerprint()
        let canonicalCommit = firstInstallDrafts.first(where: {
            $0.entryID == entryID
        })?.canonicalCommit
        let updatedAt = clock.now()
        firstInstallDraftSaveFlightCounts[entryID, default: 0] += 1
        let result = await Task.detached(priority: .utility) {
            Result {
                try store.update(
                    entryID: entryID,
                    date: normalizedDate,
                    title: title,
                    body: body,
                    pinnedMedia: pinnedMedia,
                    hiddenMedia: hiddenMedia,
                    mediaRefs: mediaRefs,
                    iCloudIdentityFingerprint: identityFingerprint,
                    preservingCanonicalCommit: canonicalCommit,
                    updatedAt: updatedAt
                )
            }
        }.value
        if let count = firstInstallDraftSaveFlightCounts[entryID], count > 1 {
            firstInstallDraftSaveFlightCounts[entryID] = count - 1
        } else {
            firstInstallDraftSaveFlightCounts.removeValue(forKey: entryID)
        }
        let record: JournalFirstInstallDraftRecord
        switch result {
        case .success(let saved):
            record = saved
            lastFirstInstallDraftSaveError = nil
        case .failure(let error):
            let draftError = error as? JournalFirstInstallDraftError
            lastFirstInstallDraftSaveError = draftError
            statusMessage = draftError == .capacityExceeded
                ? "Too many drafts are waiting for iCloud."
                : "This draft could not be saved on this iPhone."
            return nil
        }
        if let index = firstInstallDrafts.firstIndex(where: {
            $0.entryID == entryID
        }) {
            guard firstInstallDrafts[index].generation <= record.generation else {
                return firstInstallDrafts[index]
            }
            firstInstallDrafts[index] = record
        } else {
            firstInstallDrafts.append(record)
        }
        firstInstallDrafts.sort { $0.updatedAt > $1.updatedAt }
        selectedFirstInstallDraftID = entryID
        if selectedEntry.id == entryID.description {
            selectedEntry = firstInstallDraftEntry(record)
        }
        statusMessage = "Saved only on this iPhone; adding iCloud recovery copy…"
        scheduleFirstInstallDraftPromotionIfNeeded()
        scheduleMountedFirstInstallDraftPromotion(entryID: entryID)
        return record
    }

    @discardableResult
    private func createOrOpenFirstInstallDraft(
        on date: Date
    ) async -> Bool {
        await loadFirstInstallDraftsIfNeeded()
        let targetDate = Calendar.current.startOfDay(for: date)
        let record: JournalFirstInstallDraftRecord
        let fingerprint = Self.currentICloudIdentityFingerprint()
        if let existing = firstInstallDrafts.first(where: {
            isReopenableFirstInstallDraft($0, currentFingerprint: fingerprint)
                && Calendar.current.isDate($0.date, inSameDayAs: targetDate)
        }) {
            record = existing
        } else {
            let entryID = EntryID()
            guard let created = await saveFirstInstallDraft(
                entryID: entryID,
                date: targetDate,
                title: "",
                body: ""
            ) else { return false }
            record = created
        }
        selectFirstInstallDraft(record)
        return true
    }

    @discardableResult
    private func createFirstInstallDraft(on date: Date) async -> Bool {
        await loadFirstInstallDraftsIfNeeded()
        let targetDate = Calendar.current.startOfDay(for: date)
        let entryID = EntryID()
        var record = await saveFirstInstallDraft(
            entryID: entryID,
            date: targetDate,
            title: "",
            body: ""
        )
        if record == nil,
           lastFirstInstallDraftSaveError == .capacityExceeded,
           await pruneAbandonedFirstInstallDrafts() > 0 {
            record = await saveFirstInstallDraft(
                entryID: entryID,
                date: targetDate,
                title: "",
                body: ""
            )
        }
        guard let record else { return false }
        selectFirstInstallDraft(record)
        return true
    }

    /// Removes + taps that never got any writing. They hold store slots and
    /// recovery-copy space but carry nothing to lose. The draft open in the
    /// editor is never touched. Returns how many were removed.
    @discardableResult
    private func pruneAbandonedFirstInstallDrafts() async -> Int {
        let candidates = firstInstallDrafts.filter {
            $0.isAbandonedEmptyDraft && $0.entryID != selectedFirstInstallDraftID
        }
        var removed = 0
        for record in candidates {
            guard record.entryID != selectedFirstInstallDraftID,
                  let current = firstInstallDraftRecord(entryID: record.entryID),
                  current.generation == record.generation,
                  current.isAbandonedEmptyDraft
            else { continue }
            guard await recordFirstInstallDraftCloudRemoval(current) else {
                continue
            }
            let store = firstInstallDraftStore
            let disposition = await Task.detached(priority: .utility) {
                try? store.remove(
                    entryID: current.entryID,
                    throughGeneration: current.generation
                )
            }.value
            switch disposition {
            case .removed?, .missing?:
                firstInstallDrafts.removeAll {
                    $0.entryID == current.entryID
                        && $0.generation <= current.generation
                }
                removed += 1
            case .retainedNewer?, nil:
                // Writing arrived meanwhile; it is no longer abandoned.
                break
            }
        }
        return removed
    }

    private func selectFirstInstallDraft(
        _ record: JournalFirstInstallDraftRecord,
        preserveListSelection: Bool = false
    ) {
        _ = beginSelectionTransaction()
        selectedFirstInstallDraftID = record.entryID
        selectedDate = Calendar.current.startOfDay(for: record.date)
        selectedEntry = firstInstallDraftEntry(record)
        if !preserveListSelection {
            replaceEntrySelection(with: selectedEntry)
        }
        dayMedia = record.mediaRefs
        isShowingTrash = false
        isShowingTodayMemories = false
        hasUnsavedEditorDraft = false
        statusMessage = isFirstInstallDraftProtectedInICloud(
            entryID: record.entryID
        )
            ? "Write now — this draft has an iCloud recovery copy."
            : "Write now — this draft is currently saved only on this iPhone."
        refreshMediaInBackgroundIfNeeded(
            for: record.date,
            entryID: record.entryID.description,
            force: true
        )
    }

    /// Edits to existing entries made while writing was paused live only in
    /// app-local recovery checkpoints, which are excluded from device backup.
    /// Nothing but a mounted editor used to promote them, so an edit closed
    /// before writing resumed could stay on this device indefinitely. Promote
    /// every exact-base checkpoint in the background, exactly as the editor
    /// would: a CAS save against the revision it was typed on. Checkpoints on
    /// any other base still need the user's choice in the editor.
    private func scheduleDraftRecoveryCheckpointPromotionIfNeeded() {
        guard canMutateJournal,
              !draftRecoveryRequiresRestart,
              draftRecoveryCheckpointPromotionTask == nil,
              !promotableDraftRecoveryCheckpoints.isEmpty
        else { return }
        draftRecoveryCheckpointPromotionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            var promotedCount = 0
            for record in self.promotableDraftRecoveryCheckpoints {
                guard !Task.isCancelled, self.canMutateJournal else { break }
                if await self.promoteDraftRecoveryCheckpoint(record) {
                    promotedCount += 1
                }
            }
            self.draftRecoveryCheckpointPromotionTask = nil
            if promotedCount > 0 {
                self.statusMessage = promotedCount == 1
                    ? "Saved a paused edit"
                    : "Saved \(promotedCount) paused edits"
            }
        }
    }

    private var promotableDraftRecoveryCheckpoints: [JournalDraftRecoveryRecord] {
        guard let rootID = journalRepositoryRootID else { return [] }
        let localDraftIDs = Set(firstInstallDrafts.map(\.entryID))
        return draftRecoveryRecords.filter { record in
            guard record.rootID == rootID,
                  let entryID = record.entryID,
                  !localDraftIDs.contains(entryID),
                  !attemptedDraftRecoveryCheckpointPromotions.contains(
                    Self.checkpointPromotionKey(record)
                  ),
                  !isDraftRecoveryCheckpointOwnedByMountedEditor(record),
                  let canonical = versionedState.entry(logicalID: entryID),
                  !canonical.entry.sidecar.isTrashed
            else { return false }
            return record.isExactBaseEdit(of: canonical)
        }
    }

    private static func checkpointPromotionKey(
        _ record: JournalDraftRecoveryRecord
    ) -> String {
        "\(record.editorInstanceID.uuidString)#\(record.generation)"
    }

    /// The open editor promotes its own checkpoint (on its writing-available
    /// change and on every autosave); a second writer would race it into a
    /// conflict copy.
    private func isDraftRecoveryCheckpointOwnedByMountedEditor(
        _ record: JournalDraftRecoveryRecord
    ) -> Bool {
        guard isEditorInteractionActive, let entryID = record.entryID else {
            return false
        }
        return versionedState.entry(storageID: selectedEntry.id)?.id == entryID
    }

    private func promoteDraftRecoveryCheckpoint(
        _ input: JournalDraftRecoveryRecord
    ) async -> Bool {
        guard let entryID = input.entryID,
              let record = draftRecoveryRecords.first(where: {
                  $0.editorInstanceID == input.editorInstanceID
              }),
              record.generation == input.generation,
              !isDraftRecoveryCheckpointOwnedByMountedEditor(record),
              let canonical = versionedState.entry(logicalID: entryID),
              record.isExactBaseEdit(of: canonical)
        else { return false }
        attemptedDraftRecoveryCheckpointPromotions.insert(
            Self.checkpointPromotionKey(record)
        )
        let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: record.body,
            title: title
        )
        // The same leased CAS save the editor makes: the recovery store
        // re-confirms this exact checkpoint generation around the write.
        guard let execution = await performDraftRepositoryMutation(
            "Saving paused edit",
            recoveryRecord: record,
            kind: .canonicalEntry,
            operation: { mutations in
                await mutations.saveText(base: canonical, title: title, body: body)
            }
        ) else { return false }
        // Anything but a clean save keeps the checkpoint: the editor shows
        // it on that entry, and it still counts as only on this device.
        guard execution.draftRecoveryRelease != .indeterminate,
              case .committed(let changes) = execution.resolution,
              let saved = changes.upserts.first,
              record.hasSameText(as: saved.entry)
        else { return false }
        lastSavedAt = clock.now()
        _ = await removeDraftRecoveryRecord(
            editorInstanceID: record.editorInstanceID,
            throughGeneration: record.generation,
            expectedRootID: record.rootID
        )
        return true
    }

    private func scheduleFirstInstallDraftPromotionIfNeeded(
        isRetry: Bool = false
    ) {
        scheduleDraftRecoveryCheckpointPromotionIfNeeded()
        if !isRetry {
            firstInstallDraftPromotionRetryAttempt = 0
        }
        guard !isOfficialICloudJournalUnavailable,
              canMutateJournal,
              !firstInstallDrafts.isEmpty else { return }
        guard firstInstallDraftPromotionTask == nil else {
            // A trigger during a pass (Done on another draft, a commit, an
            // arriving entry) was dropped; run once more after the pass.
            firstInstallDraftPromotionNeedsRerun = true
            return
        }
        firstInstallDraftPromotionNeedsRerun = false
        firstInstallDraftPromotionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await Task.yield()
            let records = self.firstInstallDrafts
            var needsAnotherPass = false
            for record in records {
                guard !Task.isCancelled else { break }
                needsAnotherPass = await self.promoteFirstInstallDraft(record)
                    || needsAnotherPass
            }
            // A cancelled pass was already detached; never clear a newer one.
            guard !Task.isCancelled else { return }
            self.firstInstallDraftPromotionTask = nil
            if needsAnotherPass || self.firstInstallDraftPromotionNeedsRerun {
                self.scheduleFirstInstallDraftPromotionIfNeeded(isRetry: true)
            } else {
                self.scheduleFirstInstallDraftPromotionRetryIfNeeded()
            }
        }
    }

    /// A pass can leave drafts unpromoted for reasons that clear on their own
    /// (a rejected or failed commit, a commit still being confirmed, account
    /// verification). Promotion had no timer of its own, so re-check a few
    /// times after each trigger while drafts are still waiting.
    private func scheduleFirstInstallDraftPromotionRetryIfNeeded() {
        firstInstallDraftPromotionRetryTask?.cancel()
        firstInstallDraftPromotionRetryTask = nil
        let delays: [UInt64] = [2, 5, 15, 60]
        let attempt = firstInstallDraftPromotionRetryAttempt
        guard attempt < delays.count,
              canMutateJournal,
              firstInstallDrafts.contains(where: { record in
                  // The open editor's draft is promoted on Done, not on a timer.
                  !(isEditingFirstInstallDraft
                      && selectedFirstInstallDraftID == record.entryID)
              }) else { return }
        firstInstallDraftPromotionRetryAttempt = attempt + 1
        let delay = delays[attempt]
        firstInstallDraftPromotionRetryTask = Task { @MainActor [weak self] in
            try? await self?.scheduler.sleep(nanoseconds: delay * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.firstInstallDraftPromotionRetryTask = nil
            self.scheduleFirstInstallDraftPromotionIfNeeded(isRetry: true)
        }
    }

    func finishEditingFirstInstallDraftIfNeeded() {
        guard isEditingFirstInstallDraft else { return }
        selectedFirstInstallDraftID = nil
        scheduleFirstInstallDraftPromotionIfNeeded()
    }

    /// While a new iPhone entry is open, turn it into a real journal entry
    /// after a short pause in typing, so other devices see it without waiting
    /// for the editor to close. Every later write to this draft first waits
    /// for that brief commit (`waitForMountedFirstInstallDraftPromotion`), so
    /// the next generation carries the new receipt and promotes as an exact
    /// sequential edit, never as a conflict copy. Only creates and exact-base
    /// updates run here; the draft record stays until the editor closes.
    private func scheduleMountedFirstInstallDraftPromotion(entryID: EntryID) {
        #if os(iOS)
        guard isEditingFirstInstallDraft,
              selectedFirstInstallDraftID == entryID,
              !isMountedFirstInstallDraftPromotionCommitting
        else { return }
        mountedFirstInstallDraftPromotionTask?.cancel()
        let token = UUID()
        mountedFirstInstallDraftPromotionToken = token
        mountedFirstInstallDraftPromotionEntryID = entryID
        let scheduler = scheduler
        mountedFirstInstallDraftPromotionTask = Task { @MainActor [weak self] in
            try? await scheduler.sleep(nanoseconds: 2_500_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.mountedFirstInstallDraftPromotionToken == token
            else { return }
            guard self.isEditingFirstInstallDraft,
                  self.selectedFirstInstallDraftID == entryID,
                  !self.hasUnsavedEditorDraft,
                  self.firstInstallDraftSaveFlightCounts[entryID] == nil,
                  !self.isOfficialICloudJournalUnavailable,
                  self.canMutateJournal,
                  let record = self.firstInstallDraftRecord(entryID: entryID),
                  record.hasUserVisibleContent,
                  !record.isTrashed
            else {
                self.mountedFirstInstallDraftPromotionTask = nil
                self.mountedFirstInstallDraftPromotionEntryID = nil
                return
            }
            self.isMountedFirstInstallDraftPromotionCommitting = true
            _ = await self.promoteFirstInstallDraft(
                record,
                allowingMountedDraft: true
            )
            self.isMountedFirstInstallDraftPromotionCommitting = false
            if self.mountedFirstInstallDraftPromotionToken == token {
                self.mountedFirstInstallDraftPromotionTask = nil
                self.mountedFirstInstallDraftPromotionEntryID = nil
            }
        }
        #endif
    }

    /// A text save to the draft being promoted from the editor must observe
    /// that promotion's receipt, or the newer text would look like an
    /// independent edit and become a conflict copy. A promotion that has not
    /// started yet is rescheduled by the save itself. Media and Trash writes
    /// keep the text unchanged, so a race there only re-syncs that field.
    private func waitForMountedFirstInstallDraftPromotion(
        entryID: EntryID
    ) async {
        guard isMountedFirstInstallDraftPromotionCommitting,
              mountedFirstInstallDraftPromotionEntryID == entryID,
              let task = mountedFirstInstallDraftPromotionTask
        else { return }
        await task.value
    }

    private func promoteFirstInstallDraft(
        _ input: JournalFirstInstallDraftRecord,
        allowingMountedDraft: Bool = false
    ) async -> Bool {
        guard !isOfficialICloudJournalUnavailable,
              canMutateJournal,
              let currentRecord = firstInstallDrafts.first(where: {
                  $0.entryID == input.entryID
              }),
              currentRecord.generation == input.generation else {
            return false
        }
        let isMountedDraft = isEditingFirstInstallDraft
            && selectedFirstInstallDraftID == input.entryID
        if isMountedDraft, !allowingMountedDraft {
            // The mounted local-first draft is the editor's exact mutation
            // target. Promoting between two autosaves can make the second save
            // look like a divergent offline edit and create a conflict copy.
            // Only the serialized, debounced editor promotion may touch it;
            // everything else waits for the close path's safe terminal.
            return false
        }
        if !allowingMountedDraft {
            // The editor may have closed while its debounced promotion is
            // committing; never race that create with a second one.
            await waitForMountedFirstInstallDraftPromotion(entryID: input.entryID)
            guard firstInstallDrafts.first(where: {
                $0.entryID == input.entryID
            })?.generation == input.generation else {
                return true
            }
        }

        guard let currentFingerprint = Self.currentICloudIdentityFingerprint()
        else {
            statusMessage = "Your draft is safe on this iPhone while iCloud account verification finishes."
            return false
        }
        var record = currentRecord
        if let boundFingerprint = record.iCloudIdentityFingerprint,
           boundFingerprint != currentFingerprint {
            statusMessage = "An offline draft belongs to a different iCloud account and was not synced."
            return false
        }
        if record.iCloudIdentityFingerprint == nil {
            let store = firstInstallDraftStore
            let recordToBind = record
            let bound = await Task.detached(priority: .utility) {
                try? store.bindICloudIdentityFingerprint(
                    entryID: recordToBind.entryID,
                    expectedGeneration: recordToBind.generation,
                    fingerprint: currentFingerprint
                )
            }.value
            guard let bound else {
                statusMessage = "Your draft is safe on this iPhone while iCloud account verification finishes."
                return false
            }
            if let index = firstInstallDrafts.firstIndex(where: {
                $0.entryID == bound.entryID
            }), firstInstallDrafts[index].generation <= bound.generation {
                firstInstallDrafts[index] = bound
            }
            guard bound.iCloudIdentityFingerprint == currentFingerprint else {
                statusMessage = "An offline draft belongs to a different iCloud account and was not synced."
                return false
            }
            guard bound.title == record.title,
                  bound.body == record.body,
                  bound.pinnedMedia == record.pinnedMedia,
                  bound.hiddenMedia == record.hiddenMedia,
                  bound.mediaRefs == record.mediaRefs,
                  bound.isTrashed == record.isTrashed,
                  bound.date == record.date else {
                // A newer editor save won the race. Promote that generation
                // on the next pass; never replace it with this older snapshot.
                return true
            }
            record = bound
        }

        guard record.hasUserVisibleContent else {
            guard !allowingMountedDraft else { return false }
            return await finishFirstInstallDraftPromotion(
                record,
                canonicalEntryID: nil
            )
        }

        if let existing = versionedState.entry(logicalID: record.entryID) {
            let disposition = record.canonicalDispositionAgainstCommittedVersion(
                existing
            )
            if allowingMountedDraft {
                // From the open editor only an exact sequential edit may be
                // committed; anything that needs a judgment (a conflict copy,
                // a newer canonical, cleanup) waits for the editor to close.
                switch disposition {
                case .updateExactCommittedBase:
                    return await updateFirstInstallDraftFromExactCanonicalBase(
                        record,
                        canonical: existing,
                        allowingMountedDraft: true
                    )
                case .alreadySynchronized:
                    _ = await markFirstInstallDraftCanonicalCommit(
                        record,
                        canonical: existing
                    )
                    return false
                case .preserveAsConflictCopy, .mergeMissingMedia,
                     .supersededByCanonical:
                    return false
                }
            }
            switch disposition {
            case .updateExactCommittedBase:
                return await updateFirstInstallDraftFromExactCanonicalBase(
                    record,
                    canonical: existing
                )
            case .preserveAsConflictCopy:
                return await promoteFirstInstallDraftAsConflictCopy(record)
            case .supersededByCanonical:
                // The canonical entry moved on from this draft's own commit.
                // Never push the old text, media or Trash state back; drop
                // the draft once the newer pair is safely in iCloud.
                if await isFirstInstallDraftSupersessionConfirmed(
                    record,
                    canonical: existing
                ) {
                    return await finishFirstInstallDraftPromotion(
                        record,
                        canonicalEntryID: existing.id
                    )
                }
                requestCanonicalPairConfirmation(existing.locator.storageBasename)
                return false
            case .alreadySynchronized:
                // While the draft is unchanged since its commit, the
                // canonical entry owns its Trash state (a Mac may have
                // trashed or restored it); only a later local change wins.
                if !record.isUnchangedSinceCanonicalCommit {
                    guard await syncFirstInstallDraftTrashStateIfNeeded(
                        record,
                        canonicalEntryID: existing.id
                    ) else { return false }
                }
                if await isFirstInstallDraftCloudConfirmed(record, canonical: existing) {
                    return await finishFirstInstallDraftPromotion(
                        record,
                        canonicalEntryID: existing.id
                    )
                }
                _ = await markFirstInstallDraftCanonicalCommit(
                    record,
                    canonical: existing
                )
                requestCanonicalPairConfirmation(existing.locator.storageBasename)
                return false
            case .mergeMissingMedia:
                break
            }
            guard await syncFirstInstallDraftMediaIfNeeded(
                record,
                canonicalEntryID: existing.id
            ) else { return false }
            guard await syncFirstInstallDraftTrashStateIfNeeded(
                record,
                canonicalEntryID: existing.id
            ) else { return false }
            guard let latest = versionedState.entry(logicalID: existing.id)
            else { return false }
            _ = await markFirstInstallDraftCanonicalCommit(
                record,
                canonical: latest
            )
            requestCanonicalPairConfirmation(latest.locator.storageBasename)
            return false
        }

        if let commit = record.canonicalCommit {
            // This draft was already committed, but its entry is not in the
            // projection: either it has not streamed in yet or it was
            // deleted. Creating it again would resurrect a deleted entry, so
            // only a conflict copy this draft already owns may finish it.
            let conflictID = EntryID.firstInstallDraftConflictCopy(
                draftEntryID: record.entryID
            )
            guard !allowingMountedDraft,
                  versionedState.entry(logicalID: conflictID)?
                    .locator.storageBasename == commit.storageID
            else { return false }
            return await promoteFirstInstallDraftAsConflictCopy(record)
        }

        let promotionRecord = record
        let resolution = await performRepositoryMutation(
            "Syncing offline draft"
        ) { service in
            return await service.create(
                entryID: promotionRecord.entryID,
                dateString: DateFormatting.dayString(from: promotionRecord.date),
                title: promotionRecord.title,
                body: promotionRecord.body,
                mediaRefs: promotionRecord.mediaRefs,
                creationMetadata: JournalEntryCreationMetadata(
                    pinnedMedia: promotionRecord.pinnedMedia,
                    hiddenMedia: promotionRecord.hiddenMedia,
                    createdAt: promotionRecord.createdAt
                )
            )
        }
        switch resolution {
        case .committed:
            guard await syncFirstInstallDraftMediaIfNeeded(
                promotionRecord,
                canonicalEntryID: promotionRecord.entryID
            ) else { return false }
            guard await syncFirstInstallDraftTrashStateIfNeeded(
                promotionRecord,
                canonicalEntryID: promotionRecord.entryID
            ) else { return false }
            guard let canonical = versionedState.entry(
                logicalID: promotionRecord.entryID
            ) else { return false }
            _ = await markFirstInstallDraftCanonicalCommit(
                promotionRecord,
                canonical: canonical
            )
            requestCanonicalPairConfirmation(canonical.locator.storageBasename)
            return false
        case .conflict:
            guard !allowingMountedDraft else { return false }
            return await promoteFirstInstallDraftAsConflictCopy(promotionRecord)
        case .pending:
            statusMessage = "Your offline draft is being confirmed in iCloud…"
            return false
        case .requiresSnapshot, .rejected, .failed, nil:
            return false
        }
    }

    private func updateFirstInstallDraftFromExactCanonicalBase(
        _ record: JournalFirstInstallDraftRecord,
        canonical: VersionedEntry,
        allowingMountedDraft: Bool = false
    ) async -> Bool {
        let resolution = await performRepositoryMutation(
            "Syncing newer offline draft"
        ) { service in
            await service.saveText(
                base: canonical,
                title: record.title,
                body: record.body
            )
        }
        switch resolution {
        case .committed:
            guard await syncFirstInstallDraftMediaIfNeeded(
                record,
                canonicalEntryID: canonical.id
            ) else { return false }
            guard await syncFirstInstallDraftTrashStateIfNeeded(
                record,
                canonicalEntryID: canonical.id
            ) else { return false }
            guard let latest = versionedState.entry(logicalID: canonical.id)
            else { return false }
            _ = await markFirstInstallDraftCanonicalCommit(
                record,
                canonical: latest
            )
            requestCanonicalPairConfirmation(latest.locator.storageBasename)
            return false
        case .conflict:
            guard !allowingMountedDraft else { return false }
            return await promoteFirstInstallDraftAsConflictCopy(record)
        case .pending:
            statusMessage = "Your newer offline edit is being confirmed in iCloud…"
            return false
        case .requiresSnapshot, .rejected, .failed, nil:
            return false
        }
    }

    private func promoteFirstInstallDraftAsConflictCopy(
        _ record: JournalFirstInstallDraftRecord
    ) async -> Bool {
        let conflictID = EntryID.firstInstallDraftConflictCopy(
            draftEntryID: record.entryID
        )
        if let existing = versionedState.entry(logicalID: conflictID),
           record.canonicalDispositionAgainstCommittedVersion(existing)
            == .supersededByCanonical {
            // The copy was edited (or trashed) after this draft created it.
            // Writing the old draft text into it again would be a lost update.
            if await isFirstInstallDraftSupersessionConfirmed(
                record,
                canonical: existing
            ) {
                return await finishFirstInstallDraftPromotion(
                    record,
                    canonicalEntryID: conflictID
                )
            }
            requestCanonicalPairConfirmation(existing.locator.storageBasename)
            return false
        }
        if let existing = versionedState.entry(logicalID: conflictID),
           firstInstallDraftMatches(record, existing) {
            if !record.isUnchangedSinceCanonicalCommit {
                guard await syncFirstInstallDraftTrashStateIfNeeded(
                    record,
                    canonicalEntryID: conflictID
                ) else { return false }
            }
            if await isFirstInstallDraftCloudConfirmed(record, canonical: existing) {
                return await finishFirstInstallDraftPromotion(
                    record,
                    canonicalEntryID: conflictID
                )
            }
            _ = await markFirstInstallDraftCanonicalCommit(
                record,
                canonical: existing
            )
            requestCanonicalPairConfirmation(existing.locator.storageBasename)
            return false
        }
        let existing = versionedState.entry(logicalID: conflictID)
        let resolution = await performRepositoryMutation(
            "Preserving offline draft as a separate entry"
        ) { service in
            if let existing {
                return await service.saveText(
                    base: existing,
                    title: record.title,
                    body: record.body
                )
            }
            return await service.create(
                entryID: conflictID,
                dateString: DateFormatting.dayString(from: record.date),
                title: record.title,
                body: record.body,
                mediaRefs: record.mediaRefs,
                creationMetadata: JournalEntryCreationMetadata(
                    pinnedMedia: record.pinnedMedia,
                    hiddenMedia: record.hiddenMedia,
                    createdAt: record.createdAt
                )
            )
        }
        switch resolution {
        case .committed:
            if existing == nil {
                await fileCopyInSourceJournal(
                    copyID: conflictID,
                    sourceMembershipKey: record.entryID.description
                )
            }
            guard await syncFirstInstallDraftMediaIfNeeded(
                record,
                canonicalEntryID: conflictID
            ) else { return false }
            guard await syncFirstInstallDraftTrashStateIfNeeded(
                record,
                canonicalEntryID: conflictID
            ) else { return false }
            guard let canonical = versionedState.entry(logicalID: conflictID)
            else { return false }
            _ = await markFirstInstallDraftCanonicalCommit(
                record,
                canonical: canonical
            )
            requestCanonicalPairConfirmation(canonical.locator.storageBasename)
            return false
        case .pending:
            statusMessage = "Your separate offline copy is being confirmed in iCloud…"
            return false
        case .conflict, .requiresSnapshot, .rejected, .failed, nil:
            statusMessage = "Your offline draft remains safely stored on this iPhone."
            return false
        }
    }

    private func firstInstallDraftMatches(
        _ record: JournalFirstInstallDraftRecord,
        _ version: VersionedEntry
    ) -> Bool {
        record.canonicalDispositionAgainstCommittedVersion(version)
            == .alreadySynchronized
    }

    /// The draft record and its iCloud recovery copy are deleted once this
    /// returns true, so every check must prove the canonical pair is safe
    /// off this device: read back through the receive path, listed in the
    /// iCloud inventory, and reported uploaded by iCloud. A local read alone
    /// only proves the files exist in this device's ubiquity container.
    private func isFirstInstallDraftCloudConfirmed(
        _ record: JournalFirstInstallDraftRecord,
        canonical: VersionedEntry
    ) async -> Bool {
        guard isCanonicalPairObservedInICloudInventory(record, canonical),
              firstInstallDraftMatches(record, canonical)
        else { return false }
        return await isCanonicalPairUploadedToICloud(canonical)
    }

    /// Like `isFirstInstallDraftCloudConfirmed`, for a draft whose own commit
    /// has been superseded by a newer canonical revision of the same entry.
    private func isFirstInstallDraftSupersessionConfirmed(
        _ record: JournalFirstInstallDraftRecord,
        canonical: VersionedEntry
    ) async -> Bool {
        guard isCanonicalPairObservedInICloudInventory(record, canonical),
              record.canonicalDispositionAgainstCommittedVersion(canonical)
                == .supersededByCanonical
        else { return false }
        return await isCanonicalPairUploadedToICloud(canonical)
    }

    private func isCanonicalPairObservedInICloudInventory(
        _ record: JournalFirstInstallDraftRecord,
        _ canonical: VersionedEntry
    ) -> Bool {
        record.canonicalCommit?.storageID == canonical.locator.storageBasename
            && iCloudVerifiedStorageIDs.contains(
                canonical.locator.storageBasename
            )
            && (iCloudActiveInventoryStorageIDs.contains(
                canonical.locator.storageBasename
            ) || iCloudTrashInventoryStorageIDs.contains(
                canonical.locator.storageBasename
            ))
    }

    private func isCanonicalPairUploadedToICloud(
        _ version: VersionedEntry
    ) async -> Bool {
        let root = store.rootURL
        // Without iCloud there is no upload to wait for; the canonical pair
        // is the journal of record on this device.
        guard journalUsesICloud,
              JournalStore.isAppICloudContainerRoot(root) else { return true }
        let urls = [
            store.markdownURL(forEntryID: version.locator.storageBasename),
            store.sidecarURL(forEntryID: version.locator.storageBasename),
        ]
        let uploaded = await Task.detached(priority: .utility) {
            JournalICloudUploadScanner.filesAreUploaded(urls)
        }.value
        return uploaded && store.rootURL == root
    }

    private func markFirstInstallDraftCanonicalCommit(
        _ record: JournalFirstInstallDraftRecord,
        canonical: VersionedEntry
    ) async -> JournalFirstInstallDraftRecord? {
        if record.canonicalCommit?.storageID
            == canonical.locator.storageBasename,
           record.canonicalCommit?.revision == canonical.revision,
           record.canonicalCommit?.recordGeneration != nil {
            return record
        }
        let store = firstInstallDraftStore
        let committed = await Task.detached(priority: .utility) {
            try? store.markCanonicalCommit(
                entryID: record.entryID,
                expectedGeneration: record.generation,
                storageID: canonical.locator.storageBasename,
                revision: canonical.revision
            )
        }.value
        guard let committed else { return nil }
        if let index = firstInstallDrafts.firstIndex(where: {
            $0.entryID == committed.entryID
        }), firstInstallDrafts[index].generation <= committed.generation {
            firstInstallDrafts[index] = committed
            firstInstallDrafts.sort { $0.updatedAt > $1.updatedAt }
        }
        return committed
    }

    private func prioritizePendingLocalEntry(_ storageID: String) {
        iCloudEntryHydrationCoordinator?.prioritize(storageID: storageID)
        iCloudEntryHydrationCoordinator?.rescan()
    }

    /// Asks the receive path to read a committed pair back. Once it has been
    /// read back and the inventory lists it, only iCloud's upload report is
    /// missing: the journal safety monitor re-checks that, while another
    /// forced inventory read here would make promotion passes spin.
    private func requestCanonicalPairConfirmation(_ storageID: String) {
        guard !iCloudVerifiedStorageIDs.contains(storageID)
                || !(iCloudActiveInventoryStorageIDs.contains(storageID)
                    || iCloudTrashInventoryStorageIDs.contains(storageID))
        else { return }
        prioritizePendingLocalEntry(storageID)
    }

    private func firstInstallDraftMediaMatches(
        _ record: JournalFirstInstallDraftRecord,
        _ sidecar: JournalSidecar
    ) -> Bool {
        func contains(_ ref: MediaRef, in values: [MediaRef]) -> Bool {
            values.contains {
                $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref)
            }
        }
        return record.mediaRefs.allSatisfy { contains($0, in: sidecar.mediaRefs) }
            && record.pinnedMedia.allSatisfy { contains($0, in: sidecar.pinnedMedia) }
            && record.hiddenMedia.allSatisfy { contains($0, in: sidecar.hiddenMedia) }
    }

    private func syncFirstInstallDraftTrashStateIfNeeded(
        _ record: JournalFirstInstallDraftRecord,
        canonicalEntryID: EntryID
    ) async -> Bool {
        guard let current = versionedState.entry(logicalID: canonicalEntryID)
        else { return false }
        guard current.entry.sidecar.isTrashed != record.isTrashed else {
            return true
        }
        let action: EntryLifecycleAction = record.isTrashed
            ? .moveToTrash
            : .restoreFromTrash
        let label = record.isTrashed
            ? "Syncing offline Trash"
            : "Restoring offline entry"
        let resolution = await performRepositoryMutation(label) { service in
            await service.lifecycle(base: current, action: action)
        }
        guard case .committed = resolution else {
            statusMessage = record.isTrashed
                ? "This entry remains safely in local Trash and will sync again."
                : "This restored entry remains safely on this iPhone and will sync again."
            return false
        }
        return versionedState.entry(logicalID: canonicalEntryID)?
            .entry.sidecar.isTrashed == record.isTrashed
    }

    private func syncFirstInstallDraftMediaIfNeeded(
        _ record: JournalFirstInstallDraftRecord,
        canonicalEntryID: EntryID
    ) async -> Bool {
        guard let initial = versionedState.entry(logicalID: canonicalEntryID)
        else { return false }
        if firstInstallDraftMediaMatches(record, initial.entry.sidecar) {
            return true
        }

        var mutations: [MediaMutation] = []
        if !record.mediaRefs.isEmpty {
            mutations.append(.refreshMetadata(refs: record.mediaRefs))
        }
        mutations.append(contentsOf: record.pinnedMedia.map {
            .setPinned(ref: $0, isPinned: true)
        })
        mutations.append(contentsOf: record.hiddenMedia.map {
            .setHidden(ref: $0, isHidden: true)
        })

        for mutation in mutations {
            guard let base = versionedState.entry(logicalID: canonicalEntryID)
            else { return false }
            let resolution = await performRepositoryMutation(
                "Syncing offline media"
            ) { service in
                await service.applyMedia(base: base, mutation: mutation)
            }
            guard case .committed = resolution else {
                statusMessage = "Your media is safe on this iPhone and will sync again."
                return false
            }
        }
        guard let updated = versionedState.entry(logicalID: canonicalEntryID)
        else { return false }
        return firstInstallDraftMediaMatches(record, updated.entry.sidecar)
    }

    /// Returns true only when a newer local generation survived cleanup and
    /// should be promoted in a fresh pass.
    private func finishFirstInstallDraftPromotion(
        _ record: JournalFirstInstallDraftRecord,
        canonicalEntryID: EntryID?
    ) async -> Bool {
        // The editor's save target must outlive any promotion it allowed;
        // its record is cleaned up after the close path releases it.
        guard !(isEditingFirstInstallDraft
            && selectedFirstInstallDraftID == record.entryID) else {
            return false
        }
        guard await recordFirstInstallDraftCloudRemoval(record) else {
            statusMessage = "Saved to the journal; confirming draft cleanup in iCloud…"
            return false
        }
        let store = firstInstallDraftStore
        let disposition = await Task.detached(priority: .utility) {
            try? store.remove(
                entryID: record.entryID,
                throughGeneration: record.generation
            )
        }.value
        guard let disposition else {
            statusMessage = "The iCloud copy was saved, but local draft cleanup needs another attempt."
            return false
        }
        switch disposition {
        case .retainedNewer:
            let records = await Task.detached(priority: .utility) {
                try? store.loadAll()
            }.value
            if let records {
                firstInstallDrafts = JournalFirstInstallDraftStore.merging(
                    records,
                    into: firstInstallDrafts
                )
            }
            statusMessage = "A newer edit is saved on this iPhone and will sync next."
            return true
        case .removed, .missing:
            firstInstallDrafts.removeAll {
                $0.entryID == record.entryID
                    && $0.generation <= record.generation
            }
            guard selectedFirstInstallDraftID == record.entryID else {
                statusMessage = "Offline draft synced to iCloud"
                return false
            }
            if let canonicalEntryID,
               let canonical = versionedState.entry(logicalID: canonicalEntryID) {
                var reboundEntry = canonical.entry
                // `createdAt` is a verified in-memory projection and is never
                // encoded into the legacy sidecar. The physical-device path
                // can finish promotion before the branch snapshot refreshes;
                // carry the exact protected-draft origin across that brief
                // rebind so the editor never regresses to a date-only header.
                if reboundEntry.sidecar.createdAt == nil {
                    reboundEntry.sidecar.createdAt = record.createdAt
                }
                selectedFirstInstallDraftID = nil
                selectedEntry = reboundEntry
                selectedDate = reboundEntry.date
                replaceEntrySelection(with: reboundEntry)
                dayMedia = reboundEntry.sidecar.mediaRefs
                hasUnsavedEditorDraft = false
                statusMessage = "Saved to iCloud"
            } else {
                selectedFirstInstallDraftID = nil
                selectedEntry = JournalEntry(date: selectedDate)
                clearEntrySelection()
                dayMedia = []
                hasUnsavedEditorDraft = false
                statusMessage = "iCloud is ready"
            }
            return false
        }
    }

    @discardableResult
    func createOrOpenEntry(on date: Date) async -> Bool {
        guard canLeaveCurrentEditorDraft() else { return false }
        await loadFirstInstallDraftsIfNeeded()
        let targetDate = Calendar.current.startOfDay(for: date)
        let fingerprint = Self.currentICloudIdentityFingerprint()
        if firstInstallDrafts.contains(where: {
            isReopenableFirstInstallDraft($0, currentFingerprint: fingerprint)
                && Calendar.current.isDate($0.date, inSameDayAs: targetDate)
        }) {
            return await createOrOpenFirstInstallDraft(on: targetDate)
        }
        #if os(iOS)
        guard !isOfficialICloudJournalUnavailable else {
            return await createOrOpenFirstInstallDraft(on: targetDate)
        }
        #endif
        if let existing = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        })?.entry {
            await select(entry: existing, refreshMedia: true)
            return true
        }
        return await createCanonicalEntry(on: targetDate)
    }

    /// The user-facing + action is unambiguously additive. Existing same-day
    /// entries remain selectable by identity from the timeline; choosing their
    /// date again here always creates a new logical entry.
    @discardableResult
    func createNewEntry(on date: Date, inJournal journalID: String? = nil) async -> Bool {
        guard canLeaveCurrentEditorDraft() else { return false }
        await loadFirstInstallDraftsIfNeeded()
        let targetDate = Calendar.current.startOfDay(for: date)
        #if os(iOS)
        // Every new iPhone entry is local-first, even when the canonical
        // writer is already available. The durable record remains projected
        // until the receive path independently confirms its exact iCloud pair,
        // so a stale File Provider snapshot can never make it disappear.
        var created = await createFirstInstallDraft(on: targetDate)
        if !created,
           lastFirstInstallDraftSaveError == .capacityExceeded,
           !isOfficialICloudJournalUnavailable,
           canMutateJournal {
            // A full local draft store must never block new writing while
            // the iCloud journal can take the entry directly.
            created = await createCanonicalEntry(on: targetDate)
        }
        #else
        let created = await createCanonicalEntry(on: targetDate)
        #endif
        if created {
            Analytics.shared.log(.entryCreated(source: .manual))
            let target = journalID ?? newEntryDefaultJournalID
            if target != JournalBook.defaultID {
                await assignEntry(membershipKey: selectedEntry.journalMembershipKey, toJournal: target)
            }
        }
        return created
    }

    @discardableResult
    private func createCanonicalEntry(on targetDate: Date) async -> Bool {
        guard await prepareForUserInitiatedWrite() else { return false }
        let selectionToken = beginSelectionTransaction()
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        let dateString = DateFormatting.dayString(from: targetDate)
        let resolution = await performRepositoryMutation("Creating entry") { mutations in
            await mutations.create(
                dateString: dateString,
                title: "",
                body: "",
                mediaRefs: []
            )
        }
        guard selectionGeneration == selectionToken,
              case .committed(let changes) = resolution,
              let createdEntry = changes.upserts.first?.entry
        else { return false }
        selectedDate = createdEntry.date
        selectedEntry = createdEntry
        replaceEntrySelection(with: createdEntry)
        dayMedia = createdEntry.sidecar.mediaRefs
        isShowingTrash = false
        isShowingTodayMemories = false
        statusMessage = "Created \(createdEntry.dateString)"
        refreshMediaInBackgroundIfNeeded(for: targetDate, entryID: createdEntry.id, force: true)
        return true
    }

    func showTrash() {
        guard canLeaveCurrentEditorDraft() else { return }
        _ = beginSelectionTransaction()
        isShowingTrash = true
        isShowingTodayMemories = false
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false

        guard let entry = filteredTrashEntries.first else {
            selectedFirstInstallDraftID = nil
            dayMedia = []
            clearEntrySelection()
            statusMessage = "Trash is empty"
            return
        }

        selectedFirstInstallDraftID = nil
        selectedDate = Calendar.current.startOfDay(for: entry.date)
        selectedEntry = entry
        replaceEntrySelection(with: entry)
        dayMedia = entry.sidecar.mediaRefs
        statusMessage = "\(entry.dateString): in Trash"
    }

    func selectTrashEntry(date: Date) async {
        guard canLeaveCurrentEditorDraft() else { return }
        let selectionToken = beginSelectionTransaction()
        isShowingTrash = true
        isShowingTodayMemories = false
        clearEntrySelection()
        selectedDate = Calendar.current.startOfDay(for: date)
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        let targetDate = selectedDate
        statusMessage = "Previewing trashed entry \(DateFormatting.dayString(from: targetDate))"
        let entry = filteredTrashEntries.first(where: {
            Calendar.current.isDate($0.date, inSameDayAs: targetDate)
        }) ?? JournalEntry(date: targetDate)
        guard selectionGeneration == selectionToken,
              Calendar.current.isDate(selectedDate, inSameDayAs: targetDate)
        else { return }
        selectedFirstInstallDraftID = nil
        selectedEntry = entry
        replaceEntrySelection(with: entry)
        dayMedia = entry.sidecar.mediaRefs
        statusMessage = "\(entry.dateString): in Trash"
    }

    func selectTrashEntry(entry: JournalEntry, preserveListSelection: Bool = false) async {
        guard canLeaveCurrentEditorDraft() else { return }
        guard !requestTimelinePlaceholderDownload(entry) else { return }
        let selectionToken = beginSelectionTransaction()
        isShowingTrash = true
        if !preserveListSelection {
            replaceEntrySelection(with: entry)
        }
        selectedDate = Calendar.current.startOfDay(for: entry.date)
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        isLoadingDayMedia = false
        let entryID = entry.id
        statusMessage = "Previewing trashed entry \(entry.dateString)"
        if let localDraft = firstInstallDrafts.first(where: {
            $0.isTrashed && $0.entryID.description == entryID
        }) {
            guard selectionGeneration == selectionToken else { return }
            let loadedEntry = firstInstallDraftEntry(localDraft)
            selectedFirstInstallDraftID = nil
            selectedEntry = loadedEntry
            if !preserveListSelection {
                replaceEntrySelection(with: loadedEntry)
            }
            selectedDate = loadedEntry.date
            dayMedia = loadedEntry.sidecar.mediaRefs
            statusMessage = "\(loadedEntry.dateString): in Trash"
            return
        }
        guard let loadedEntry = versionedState.entry(storageID: entryID)?.entry,
              loadedEntry.sidecar.isTrashed
        else {
            statusMessage = "The trashed entry is no longer available."
            return
        }
        guard selectionGeneration == selectionToken else { return }
        selectedFirstInstallDraftID = nil
        selectedEntry = loadedEntry
        if !preserveListSelection {
            replaceEntrySelection(with: loadedEntry)
        }
        selectedDate = loadedEntry.date
        dayMedia = loadedEntry.sidecar.mediaRefs
        statusMessage = "\(loadedEntry.dateString): in Trash"
    }

    func refreshSelectedMedia() {
        startMediaRefresh(for: selectedDate, entryID: selectedEntry.id, userInitiated: true)
    }

    /// The scan state for the entry currently in the editor, or `.idle`.
    var selectedDayMediaScanState: DayMediaScanState {
        dayMediaScanEntryID == selectedEntry.id ? dayMediaScanState : .idle
    }

    private func setDayMediaScanState(_ state: DayMediaScanState, for entryID: String) {
        dayMediaScanEntryID = entryID
        dayMediaScanState = state
    }

    private func clearDayMediaScanState(for entryID: String) {
        guard dayMediaScanEntryID == entryID else { return }
        dayMediaScanState = .idle
    }

    func mediaRefsForPicker(on date: Date) async -> [MediaRef] {
        let targetDate = Calendar.current.startOfDay(for: date)
        let savedRefs = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        })?.entry.sidecar.mediaRefs ?? []

        // Opening the media picker is an explicit user action, so this is one
        // of the small number of paths allowed to present Photos consent.
        let liveRefs = await readableMediaRefsIfAvailable(
            on: targetDate,
            requestPermissionIfNeeded: true
        ) ?? []
        let refs = Self.mergeMediaRefs(savedRefs + liveRefs).sorted(by: Self.compareMediaChronologically)
        statusMessage = refs.isEmpty
            ? "No media found for \(DateFormatting.dayString(from: targetDate))"
            : "Found \(refs.count) media for \(DateFormatting.dayString(from: targetDate))"
        return refs
    }

    private static func mergeMediaRefs(_ refs: [MediaRef]) -> [MediaRef] {
        JournalMediaRefMerge.merge(refs)
    }

    func noteICloudTimelineEntryVisibility(
        _ entry: JournalEntry,
        isVisible: Bool
    ) {
        iCloudEntryHydrationCoordinator?.setVisible(
            storageID: entry.id,
            isVisible: isVisible
        )
    }

    /// Editor presentation is an interaction-critical lane. Keep iCloud text
    /// streaming alive, but reduce its main-actor and I/O admission until the
    /// user returns to the timeline.
    func setEditorInteractionActive(_ isActive: Bool) {
        guard isEditorInteractionActive != isActive else { return }
        isEditorInteractionActive = isActive
        iCloudEntryHydrationCoordinator?.setInteractionActive(isActive)
    }

    func ensureTimelineMediaIndexed(for entries: [JournalEntry]) {
        let prioritized = entries.sorted { lhs, rhs in
            let lhsIsEmpty = lhs.sidecar.mediaRefs.isEmpty
            let rhsIsEmpty = rhs.sidecar.mediaRefs.isEmpty
            if lhsIsEmpty != rhsIsEmpty {
                return lhsIsEmpty
            }
            if lhs.date != rhs.date {
                return lhs.date > rhs.date
            }
            return lhs.id > rhs.id
        }
        for entry in prioritized {
            ensureTimelineMediaIndexed(for: entry)
        }
    }

    func ensureTimelineMediaIndexed(for entry: JournalEntry) {
        guard shouldQueueTimelineMediaIndex(for: entry),
              let target = entryMutationTarget(storageID: entry.id)
        else { return }
        let job = TimelineMediaIndexJob(target: target, date: entry.date)
        guard !queuedTimelineMediaIndexIDs.contains(job.entryID) else { return }
        queuedTimelineMediaIndexIDs.insert(job.entryID)
        timelineMediaIndexQueue.append(job)
        automaticTimelineMediaIndexMarks[job.entryID] = clock.now()
        startTimelineMediaIndexWorkerIfNeeded()
    }

    private var shouldDisableAutomaticTimelineMediaIndexForTesting: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_TIMELINE_MEDIA_INDEX_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX"
        ] == "1"
        #else
        return false
        #endif
    }

    private func shouldQueueTimelineMediaIndex(for entry: JournalEntry) -> Bool {
        guard !shouldDisableAutomaticTimelineMediaIndexForTesting,
              !needsJournalFolderSetup,
              !entry.sidecar.isTrashed,
              entry.hasUserVisibleContent,
              permissionState.canRead
        else { return false }
        if let lastIndexed = automaticTimelineMediaIndexMarks[entry.id],
           clock.now().timeIntervalSince(lastIndexed) < 600 {
            return false
        }
        if entry.sidecar.mediaRefs.isEmpty {
            return true
        }
        return clock.now().timeIntervalSince(entry.sidecar.updatedAt) > 43_200
    }

    private func startTimelineMediaIndexWorkerIfNeeded() {
        guard timelineMediaIndexTask == nil else { return }
        timelineMediaIndexTask = Task { [weak self] in
            await self?.runTimelineMediaIndexWorker()
        }
    }

    private func runTimelineMediaIndexWorker() async {
        while !Task.isCancelled {
            // Draft promotion is the writing that matters most; automatic
            // media writes compete with it for the writer and move revisions
            // its receipts are bound to. Index once promotion is idle.
            if isPromotingLocalDrafts {
                try? await scheduler.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            guard let job = popTimelineMediaIndexJob() else {
                timelineMediaIndexTask = nil
                return
            }
            await indexTimelineMedia(job)
            try? await scheduler.sleep(nanoseconds: 250_000_000)
        }
        timelineMediaIndexTask = nil
    }

    private func popTimelineMediaIndexJob() -> TimelineMediaIndexJob? {
        guard !timelineMediaIndexQueue.isEmpty else { return nil }
        let job = timelineMediaIndexQueue.removeFirst()
        queuedTimelineMediaIndexIDs.remove(job.entryID)
        return job
    }

    private var isPromotingLocalDrafts: Bool {
        firstInstallDraftPromotionTask != nil
            || draftRecoveryCheckpointPromotionTask != nil
            || isMountedFirstInstallDraftPromotionCommitting
    }

    private func indexTimelineMedia(_ job: TimelineMediaIndexJob) async {
        guard rootCoordinator.isCurrent(job.target.rootSession),
              repositorySession?.id == job.target.repositorySessionID,
              !hasUnsavedEditorDraft,
              // An entry a draft record is still bound to is the promotion's
              // to change; an automatic media write would move its revision.
              !firstInstallDrafts.contains(where: {
                  $0.entryID == job.target.logicalID
              }),
              let initial = versionedState.entry(logicalID: job.target.logicalID),
              initial.entry.hasUserVisibleContent,
              !initial.entry.sidecar.isTrashed
        else { return }
        guard initial.entry.sidecar.mediaRefs.isEmpty
                || clock.now().timeIntervalSince(initial.entry.sidecar.updatedAt) > 43_200
        else { return }
        let refs: [MediaRef]
        if let injectedRefsForUITesting = job.injectedRefsForUITesting {
            try? await scheduler.sleep(nanoseconds: 800_000_000)
            refs = injectedRefsForUITesting
        } else {
            guard let loadedRefs = await readableMediaRefsIfAvailable(
                on: job.date,
                requestPermissionIfNeeded: false
            ),
                  !loadedRefs.isEmpty
            else { return }
            refs = loadedRefs
        }
        guard !Task.isCancelled,
              rootCoordinator.isCurrent(job.target.rootSession),
              repositorySession?.id == job.target.repositorySessionID,
              !hasUnsavedEditorDraft,
              let base = versionedState.entry(logicalID: job.target.logicalID)
        else { return }
        let merged = Self.mergeMediaRefs(base.entry.sidecar.mediaRefs + refs)
        guard Self.hasDurableMediaChange(merged, from: base.entry.sidecar.mediaRefs) else { return }
        writerTrace("media: timeline index persists")
        let resolution = await performRepositoryMutation(
            "Indexing timeline media",
            expectedRootSession: job.target.rootSession,
            expectedRepositorySessionID: job.target.repositorySessionID,
            requiresCleanEditorDraft: true
        ) { service in
            await service.applyMedia(base: base, mutation: .refreshMetadata(refs: refs))
        }
        if case .committed = resolution,
           !Task.isCancelled,
           rootCoordinator.isCurrent(job.target.rootSession),
           repositorySession?.id == job.target.repositorySessionID {
            lastMediaRefreshAt = clock.now()
        }
    }

    private func cancelTimelineMediaIndexing() {
        timelineMediaIndexTask?.cancel()
        timelineMediaIndexTask = nil
        timelineMediaIndexQueue.removeAll()
        queuedTimelineMediaIndexIDs.removeAll()
    }

    private func refreshMediaInBackgroundIfNeeded(for date: Date, entryID: String, force: Bool = false) {
        guard !needsJournalFolderSetup else { return }
        // Automatic indexing may use an existing grant, but must not surprise
        // a first-run user with a Photos permission sheet before they ask to
        // add or view media.
        if !permissionState.canRead, dayMedia.isEmpty {
            // Tell the editor why the media strip is empty (issue #3). When
            // the scan does start below, it replaces this with `.scanning`.
            setDayMediaScanState(.needsPhotosAccess(permissionState), for: entryID)
        }
        guard permissionState.canRead || usesUITestFirstInstallMediaFixture else {
            return
        }
        startPhotoLibraryChangeObservationIfNeeded()
        let key = DateFormatting.dayString(from: date)
        if !force,
           let lastRefresh = automaticMediaRefreshMarks[key],
           clock.now().timeIntervalSince(lastRefresh) < 300 {
            return
        }
        automaticMediaRefreshMarks[key] = clock.now()
        startMediaRefresh(for: date, entryID: entryID, userInitiated: false)
    }

    private func startPhotoLibraryChangeObservationIfNeeded() {
        guard photoLibraryChangeObservationTask == nil,
              permissionState.canRead || usesUITestFirstInstallMediaFixture
        else { return }
        let expectedPhotoChangeRootSession = rootCoordinator.snapshot().currentSession
        let expectedPhotoChangeRepositoryRootID = journalRepositoryRootID
        let events = mediaLibrary.changeEvents(
            allowsUITestPhotoChangeFixture: usesUITestFirstInstallMediaFixture
                && expectedPhotoChangeRootSession != nil
                && expectedPhotoChangeRepositoryRootID != nil
        )
        photoLibraryChangeObservationTask = Task { @MainActor [weak self] in
            guard let self,
                  let expectedPhotoChangeRootSession,
                  let expectedPhotoChangeRepositoryRootID,
                  self.rootCoordinator.isCurrent(expectedPhotoChangeRootSession),
                  self.journalRepositoryRootID == expectedPhotoChangeRepositoryRootID
            else { return }
            for await event in events {
                guard !Task.isCancelled,
                      self.rootCoordinator.isCurrent(expectedPhotoChangeRootSession),
                      self.journalRepositoryRootID == expectedPhotoChangeRepositoryRootID
                else { return }
                self.lastObservedPhotoLibraryChangeSequence = max(
                    self.lastObservedPhotoLibraryChangeSequence,
                    event.sequence
                )
                self.schedulePhotoLibraryChangeRefresh(
                    expectedRootSession: expectedPhotoChangeRootSession,
                    expectedRepositoryRootID: expectedPhotoChangeRepositoryRootID
                )
            }
        }
    }

    private func schedulePhotoLibraryChangeRefresh(
        expectedRootSession: JournalRootSessionIdentity,
        expectedRepositoryRootID: JournalRootID
    ) {
        photoLibraryChangeDebounceTask?.cancel()
        let expectedPhotoChangeRootSession = expectedRootSession
        let expectedPhotoChangeRepositoryRootID = expectedRepositoryRootID
        let targetDate = Calendar.current.startOfDay(for: selectedDate)
        let targetEntryID = selectedEntry.id
        let scheduler = scheduler
        photoLibraryChangeDebounceTask = Task { @MainActor [weak self] in
            do {
                try await scheduler.sleep(nanoseconds: 750_000_000)
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.rootCoordinator.isCurrent(expectedPhotoChangeRootSession),
                  self.journalRepositoryRootID == expectedPhotoChangeRepositoryRootID
            else { return }

            // A canonical editor autosave normally settles within 900 ms. Give
            // that write a bounded chance to finish so a Photos event is not
            // discarded merely because the user was typing when it arrived.
            for _ in 0..<12 where self.hasUnsavedEditorDraft
                && !self.isEditingFirstInstallDraft {
                do {
                    try await scheduler.sleep(nanoseconds: 100_000_000)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  self.rootCoordinator.isCurrent(expectedPhotoChangeRootSession),
                  self.journalRepositoryRootID == expectedPhotoChangeRepositoryRootID,
                  !self.isShowingTrash,
                  Calendar.current.isDate(
                      self.selectedDate,
                      inSameDayAs: targetDate
                  ),
                  self.selectedEntry.id == targetEntryID,
                  !self.hasUnsavedEditorDraft || self.isEditingFirstInstallDraft
            else { return }
            self.refreshMediaInBackgroundIfNeeded(
                for: targetDate,
                entryID: targetEntryID,
                force: true
            )
        }
    }

    private func resetPhotoLibraryChangeObservationState() {
        photoLibraryChangeObservationTask?.cancel()
        photoLibraryChangeObservationTask = nil
        photoLibraryChangeDebounceTask?.cancel()
        photoLibraryChangeDebounceTask = nil
        lastObservedPhotoLibraryChangeSequence = 0
    }

    private func startMediaRefresh(for date: Date, entryID: String, userInitiated: Bool) {
        mediaRefreshTask?.cancel()
        let targetDate = Calendar.current.startOfDay(for: date)
        let targetEntryID = entryID
        if dayMedia.isEmpty || dayMediaScanEntryID == entryID {
            setDayMediaScanState(.scanning, for: entryID)
        }
        if userInitiated {
            isLoadingDayMedia = true
            statusMessage = "Checking Photos for \(DateFormatting.dayString(from: targetDate))..."
        }
        let scheduler = scheduler
        mediaRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !userInitiated {
                // Existing sidecar media is already paintable. Leave the first
                // two seconds entirely to navigation and scrolling, then scan
                // Photos for additions only if this editor is still mounted.
                do {
                    try await scheduler.sleep(nanoseconds: 2_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      Calendar.current.isDate(
                          self.selectedDate,
                          inSameDayAs: targetDate
                      ),
                      self.selectedEntry.id == targetEntryID
                else {
                    self.clearDayMediaScanState(for: targetEntryID)
                    return
                }
                self.isLoadingDayMedia = true
                if self.dayMedia.isEmpty {
                    self.statusMessage = "Checking Photos for \(DateFormatting.dayString(from: targetDate))..."
                }
            }
            await self.refreshMediaRefs(
                for: targetDate,
                entryID: targetEntryID,
                userInitiated: userInitiated
            )
        }
    }

    private func refreshMediaRefs(for date: Date, entryID: String, userInitiated: Bool) async {
        defer {
            if Calendar.current.isDate(selectedDate, inSameDayAs: date), selectedEntry.id == entryID {
                isLoadingDayMedia = false
            }
        }
        let liveRefs = await readableMediaRefsIfAvailable(
            on: date,
            requestPermissionIfNeeded: userInitiated
        )
        if !Task.isCancelled {
            if liveRefs != nil {
                clearDayMediaScanState(for: entryID)
            } else if dayMedia.isEmpty {
                // nil means Photos did not answer (timeout or error) or access
                // is missing; an empty array is a day that has no photos.
                setDayMediaScanState(
                    permissionState.canRead ? .failed : .needsPhotosAccess(permissionState),
                    for: entryID
                )
            } else {
                clearDayMediaScanState(for: entryID)
            }
        }
        guard !Task.isCancelled,
              Calendar.current.isDate(selectedDate, inSameDayAs: date),
              selectedEntry.id == entryID,
              (!hasUnsavedEditorDraft || isEditingFirstInstallDraft)
        else { return }
        if let refs = liveRefs {
            if isEditingFirstInstallDraft,
               let draftID = selectedFirstInstallDraftID,
               draftID.description == entryID,
               let current = firstInstallDrafts.first(where: {
                   $0.entryID == draftID
               }) {
                let updated: JournalFirstInstallDraftRecord
                if refs.isEmpty
                    || Self.mergeMediaRefs(current.mediaRefs + refs)
                        == current.mediaRefs {
                    updated = current
                } else {
                    let store = firstInstallDraftStore
                    let updatedAt = clock.now()
                    let saved = await Task.detached(priority: .utility) {
                        try? store.updateMedia(
                            entryID: current.entryID,
                            date: current.date,
                            mutations: [.refreshMetadata(refs: refs)],
                            preservingCanonicalCommit: current.canonicalCommit,
                            updatedAt: updatedAt
                        )
                    }.value
                    guard let saved else { return }
                    if let index = firstInstallDrafts.firstIndex(where: {
                        $0.entryID == saved.entryID
                    }), firstInstallDrafts[index].generation <= saved.generation {
                        firstInstallDrafts[index] = saved
                        firstInstallDrafts.sort { $0.updatedAt > $1.updatedAt }
                    }
                    scheduleFirstInstallDraftPromotionIfNeeded()
                    updated = saved
                }
                guard !Task.isCancelled,
                      selectedFirstInstallDraftID == draftID,
                      selectedEntry.id == entryID else { return }
                selectedEntry = firstInstallDraftEntry(updated)
                dayMedia = updated.mediaRefs
                lastMediaRefreshAt = clock.now()
                statusMessage = selectedMediaHydrationLine
                startMediaHydration(
                    for: date,
                    entryID: entryID,
                    refs: dayMedia,
                    userInitiated: userInitiated
                )
                return
            }
            let canPersistMediaRefs = selectedEntry.hasUserVisibleContent
                || entries.contains(where: { $0.id == entryID })
                || trashEntries.contains(where: { $0.id == entryID })
            if canPersistMediaRefs,
               let target = entryMutationTarget(storageID: entryID) {
                let base = target.base
                let merged = Self.mergeMediaRefs(base.entry.sidecar.mediaRefs + refs)
                guard Self.hasDurableMediaChange(merged, from: base.entry.sidecar.mediaRefs) else {
                    dayMedia = base.entry.sidecar.mediaRefs
                    statusMessage = selectedMediaHydrationLine
                    startMediaHydration(
                        for: date,
                        entryID: entryID,
                        refs: dayMedia,
                        userInitiated: userInitiated
                    )
                    return
                }
                writerTrace("media: refreshMediaRefs persists")
                let resolution = await performRepositoryMutation(
                    "Updating media refs",
                    expectedRootSession: target.rootSession,
                    expectedRepositorySessionID: target.repositorySessionID,
                    requiresCleanEditorDraft: true
                ) { service in
                    await service.applyMedia(base: base, mutation: .refreshMetadata(refs: refs))
                }
                if case .committed = resolution {
                    lastMediaRefreshAt = clock.now()
                }
            } else if !canPersistMediaRefs {
                guard userInitiated else {
                    dayMedia = selectedEntry.sidecar.mediaRefs
                    statusMessage = "Create this entry before attaching Photos."
                    return
                }
                selectedEntry.sidecar.mediaRefs = refs
                selectedEntry.sidecar.pinnedMedia = refs
            }
            dayMedia = selectedEntry.sidecar.mediaRefs
            statusMessage = selectedMediaHydrationLine
            startMediaHydration(
                for: date,
                entryID: entryID,
                refs: dayMedia,
                userInitiated: userInitiated
            )
        } else {
            statusMessage = permissionState.canRead
                ? "Photos check timed out; showing saved media refs"
                : "Photos permission: \(permissionState.displayName)"
            if permissionState.canRead {
                startMediaHydration(
                    for: date,
                    entryID: entryID,
                    refs: dayMedia,
                    userInitiated: userInitiated
                )
            }
        }
    }

    private func startMediaHydration(for date: Date, entryID: String, refs: [MediaRef], userInitiated: Bool) {
        guard permissionState.canRead else { return }
        let targetDate = Calendar.current.startOfDay(for: date)
        let targetEntryID = entryID
        let candidates = refs
            .filter { $0.mediaType == .photo || $0.mediaType == .video || $0.externalPath != nil }
            .filter { ref in
                shouldHydrate(ref, userInitiated: userInitiated)
            }
        guard !candidates.isEmpty else { return }
        mediaHydrationTask?.cancel()
        if userInitiated {
            statusMessage = "Preparing \(candidates.count) originals..."
        }
        mediaHydrationTask = Task { [weak self] in
            await self?.hydrateMediaOriginals(for: targetDate, entryID: targetEntryID, refs: candidates)
        }
    }

    private func shouldHydrate(_ ref: MediaRef, userInitiated: Bool) -> Bool {
        guard ref.mediaType == .photo || ref.mediaType == .video || ref.externalPath != nil else { return false }
        switch ref.resolvedAvailabilityStatus {
        case .localOriginal:
            return false
        case .downloading:
            if userInitiated { return true }
            guard let updatedAt = ref.availabilityUpdatedAt else { return true }
            return clock.now().timeIntervalSince(updatedAt) > 90
        case .iCloud, .lowRes, .unavailable:
            return true
        }
    }

    private func hydrateMediaOriginals(for date: Date, entryID: String, refs: [MediaRef]) async {
        let library = mediaLibrary
        let resolvedRefs = await Task.detached(priority: .userInitiated) {
            refs.map { library.resolveMediaRef($0) }
        }.value
        guard !Task.isCancelled,
              Calendar.current.isDate(selectedDate, inSameDayAs: date),
              selectedEntry.id == entryID,
              !isShowingTrash else { return }

        for (original, resolvedRef) in zip(refs, resolvedRefs)
            where Self.hasDurableMediaChange(resolvedRef, from: original) {
            guard !hasUnsavedEditorDraft,
                  let target = entryMutationTarget(storageID: entryID) else { return }
            writerTrace("media: hydrate persists a resolved ref")
            _ = await performRepositoryMutation(
                "Resolving media ref",
                expectedRootSession: target.rootSession,
                expectedRepositorySessionID: target.repositorySessionID,
                requiresCleanEditorDraft: true
            ) { service in
                await service.applyMedia(
                    base: target.base,
                    mutation: .refreshMetadata(refs: [resolvedRef])
                )
            }
            guard !Task.isCancelled,
                  Calendar.current.isDate(selectedDate, inSameDayAs: date),
                  selectedEntry.id == entryID else { return }
        }

        for ref in resolvedRefs {
            await applyMediaAvailability(
                MediaAvailabilityResult(status: .downloading, progress: 0, detail: "Hydrating original"),
                to: ref,
                for: date,
                entryID: entryID
            )
        }

        let outcomes = await mediaHydrationCoordinator.hydrate(resolvedRefs) { [weak self] update in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.applyMediaAvailability(
                    MediaAvailabilityResult(
                        status: .downloading,
                        progress: update.fraction,
                        detail: "Hydrating original"
                    ),
                    to: update.ref,
                    for: date,
                    entryID: entryID
                )
            }
        }

        guard !Task.isCancelled,
              Calendar.current.isDate(selectedDate, inSameDayAs: date),
              selectedEntry.id == entryID else { return }
        for outcome in outcomes {
            guard let availability = outcome.availability else { continue }
            await applyMediaAvailability(
                availability,
                to: outcome.ref,
                for: date,
                entryID: entryID
            )
        }
    }

    private func applyMediaAvailability(
        _ result: MediaAvailabilityResult,
        to ref: MediaRef,
        for date: Date,
        entryID: String
    ) async {
        guard Calendar.current.isDate(selectedDate, inSameDayAs: date),
              selectedEntry.id == entryID
        else { return }
        // Download state is this device's moment-to-moment view of Photos.
        // Committing it re-saved the shared entry on every check, and each
        // save restarted the check: one open entry wrote a revision every few
        // seconds, kept every device's writer refreshing, and flickered
        // "Not backed up". Keep it in memory only.
        selectedEntry = selectedEntry.applyingAvailability(result, to: ref)
        dayMedia = updateAvailability(in: dayMedia, matching: ref, result: result)
        statusMessage = selectedMediaHydrationLine
    }

    /// Resolving a ref stamps `lastSeenAt` and this device's availability on
    /// every pass; only a change to what identifies the media is worth a
    /// shared revision.
    private static func hasDurableMediaChange(
        _ resolved: MediaRef,
        from original: MediaRef
    ) -> Bool {
        durableMediaRef(resolved) != durableMediaRef(original)
    }

    /// Whether a refreshed list differs from the saved one in anything that
    /// is worth a shared revision (see `hasDurableMediaChange`).
    private static func hasDurableMediaChange(
        _ merged: [MediaRef],
        from saved: [MediaRef]
    ) -> Bool {
        merged.map(durableMediaRef) != saved.map(durableMediaRef)
    }

    private static func durableMediaRef(_ source: MediaRef) -> MediaRef {
        var ref = source
        ref.deviceIdentifiers = ref.deviceIdentifiers.mapValues {
            MediaDeviceIdentifier(
                localIdentifier: $0.localIdentifier,
                displayName: $0.displayName,
                lastSeenAt: .distantPast
            )
        }
        ref.availabilityByDevice = [:]
        ref.availabilityStatus = nil
        ref.availabilityProgress = nil
        ref.availabilityUpdatedAt = nil
        ref.availabilityDetail = nil
        return ref
    }

    private func updateAvailability(
        in refs: [MediaRef],
        matching ref: MediaRef,
        result: MediaAvailabilityResult
    ) -> [MediaRef] {
        refs.map { current in
            guard current.representsSameMedia(as: ref) else { return current }
            return current.withAvailability(result)
        }
    }

    private func readableMediaRefsIfAvailable(
        on date: Date,
        requestPermissionIfNeeded: Bool
    ) async -> [MediaRef]? {
        #if UI_TEST_SUPPORT
        if usesUITestFirstInstallMediaFixture {
            permissionState = .authorized
            if let delay = ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_DAY_MEDIA_DELAY_MS"
            ].flatMap(Int.init), delay > 0 {
                // Simulates a slow Photos scan for the media placeholder tests.
                try? await scheduler.sleep(for: .milliseconds(delay))
            }
            var refs = [
                MediaRef(
                    globalKey: "ui-test:first-install-day-media",
                    creationDate: Calendar.current.startOfDay(for: date)
                        .addingTimeInterval(12 * 60 * 60),
                    mediaType: .photo,
                    filename: "first-install-day-media.heic",
                    pixelWidth: 3024,
                    pixelHeight: 4032,
                    availabilityStatus: .unavailable,
                    availabilityDetail: "First-install media fixture"
                )
            ]
            if ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_PHOTO_CHANGE_MEDIA"
            ] == "1", lastObservedPhotoLibraryChangeSequence > 0 {
                refs.append(
                    MediaRef(
                        globalKey: "ui-test:first-install-day-media-late",
                        creationDate: Calendar.current.startOfDay(for: date)
                            .addingTimeInterval(13 * 60 * 60),
                        mediaType: .photo,
                        filename: "first-install-day-media-late.heic",
                        pixelWidth: 4032,
                        pixelHeight: 3024,
                        availabilityStatus: .unavailable,
                        availabilityDetail: "Photo change fixture"
                    )
                )
            }
            if ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_DAY_MEDIA_FAILURE"
            ] == "once", !didConsumeUITestDayMediaFailure {
                didConsumeUITestDayMediaFailure = true
                return nil
            }
            return refs
        }
        #endif
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return []
        }
        if ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1" {
            // General UI acceptance should not attach to the user's Photos
            // database or trigger system authorization. Dedicated media tests
            // use explicit fixtures and leave this switch unset.
            return []
        }
        #endif
        guard let currentPermission = await currentPhotoPermissionWithTimeout() else {
            return nil
        }
        permissionState = currentPermission
        if permissionState == .notDetermined {
            guard requestPermissionIfNeeded else {
                // Startup, iCloud materialization, timeline indexing, entry
                // selection, and foreground refresh are never permission
                // gestures. Only an explicit media action may cross this
                // boundary and ask iOS for Photos access.
                return nil
            }
            let requestedPermission = await withTimeout(seconds: 14) { [mediaLibrary] in
                await mediaLibrary.requestAuthorization(timeoutSeconds: 12)
            }
            permissionState = requestedPermission ?? mediaLibrary.authorizationState()
            guard permissionState.canRead else {
                return nil
            }
        }
        if permissionState.canRead {
            startPhotoLibraryChangeObservationIfNeeded()
            let library = mediaLibrary
            return await withTimeout(seconds: 8) {
                await library.mediaRefs(on: date)
            }
        }

        guard requestPermissionIfNeeded,
              permissionState == .unknown else {
            return nil
        }

        let library = mediaLibrary
        let refs = await withTimeout(seconds: 4) {
            await library.mediaRefs(on: date)
        } ?? []
        if !refs.isEmpty {
            permissionState = .authorized
            return refs
        }
        return nil
    }

    private var usesUITestFirstInstallMediaFixture: Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA"
        ] == "1"
        #else
        return false
        #endif
    }

    private func currentPhotoPermissionWithTimeout() async -> PhotoPermissionState? {
        let library = mediaLibrary
        return await withTimeout(seconds: 2) {
            library.authorizationState()
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: UInt64,
        operation: @escaping @Sendable () async -> T
    ) async -> T? {
        await withCheckedContinuation { continuation in
            let box = TimeoutContinuationBox(continuation)
            Task.detached(priority: .userInitiated) {
                box.resume(returning: await operation())
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .seconds(Int(seconds))) {
                box.resume(returning: nil)
            }
        }
    }

    func moveSelectedDate(by days: Int) async {
        guard let date = Calendar.current.date(byAdding: .day, value: days, to: selectedDate) else { return }
        await select(date: date)
    }

    @discardableResult
    func moveSelectedEntry(to targetDate: Date) async -> Bool {
        guard canLeaveCurrentEditorDraft() else { return false }
        let sourceDate = selectedDate
        let normalizedTargetDate = Calendar.current.startOfDay(for: targetDate)
        if Calendar.current.isDate(sourceDate, inSameDayAs: normalizedTargetDate) {
            return true
        }

        guard selectedEntry.hasUserVisibleContent else {
            await select(date: normalizedTargetDate, refreshMedia: false)
            return true
        }

        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        let sourceEntryID = selectedEntry.id
        guard let base = versionedState.entry(storageID: sourceEntryID) else {
            statusMessage = "Save this entry before moving it."
            return false
        }
        return await moveEntry(base, to: normalizedTargetDate)
    }

    @discardableResult
    func moveEntry(from sourceDate: Date, to targetDate: Date) async -> Bool {
        let normalizedSourceDate = Calendar.current.startOfDay(for: sourceDate)
        let normalizedTargetDate = Calendar.current.startOfDay(for: targetDate)
        if Calendar.current.isDate(normalizedSourceDate, inSameDayAs: selectedDate) {
            return await moveSelectedEntry(to: normalizedTargetDate)
        }

        guard let base = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: normalizedSourceDate)
        }) else {
            statusMessage = "No saved entry exists for this date."
            return false
        }
        return await moveEntry(base, to: normalizedTargetDate)
    }

    @discardableResult
    func moveEntry(_ entry: JournalEntry, to targetDate: Date) async -> Bool {
        if entry.id == selectedEntry.id, !isShowingTrash {
            return await moveSelectedEntry(to: targetDate)
        }

        let normalizedTargetDate = Calendar.current.startOfDay(for: targetDate)
        guard let base = versionedState.entry(storageID: entry.id) else {
            statusMessage = "The entry is no longer available."
            return false
        }
        return await moveEntry(base, to: normalizedTargetDate)
    }

    /// A list date editor can remain open while the journal root changes.
    /// Resolve and freeze the exact base plus repository session only after
    /// validating the target captured when the menu opened.
    @discardableResult
    func moveMountedEntry(
        _ target: MountedEntryLifecycleTarget,
        to targetDate: Date
    ) async -> Bool {
        guard isCurrentMountedLifecycleTarget(target) else {
            statusMessage = "This entry changed while the date menu was open."
            return false
        }
        guard canLeaveCurrentEditorDraft() else { return false }
        let normalizedTargetDate = Calendar.current.startOfDay(for: targetDate)
        guard let base = versionedState.entry(storageID: target.storageID),
              !base.entry.sidecar.isTrashed else {
            statusMessage = "The entry is no longer available."
            return false
        }
        if Calendar.current.isDate(base.entry.date, inSameDayAs: normalizedTargetDate) {
            return true
        }
        guard let context = activeRepositoryContext(),
              rootCoordinator.isCurrent(context.rootSession),
              repositorySession?.id == context.repositorySessionID else {
            return false
        }
        return await moveEntry(
            base,
            to: normalizedTargetDate,
            expectedRootSession: context.rootSession,
            expectedRepositorySessionID: context.repositorySessionID
        )
    }

    private func moveEntry(
        _ base: VersionedEntry,
        to targetDate: Date,
        expectedRootSession: JournalRootSessionIdentity? = nil,
        expectedRepositorySessionID: JournalRepositorySessionID? = nil
    ) async -> Bool {
        let dateString = DateFormatting.dayString(from: targetDate)
        let locator: StorageLocator
        do {
            locator = try StorageLocator.current(entryID: base.id, dateString: dateString)
        } catch {
            statusMessage = "The target entry date is invalid."
            return false
        }
        let resolution = await performRepositoryMutation(
            "Moving entry date",
            expectedRootSession: expectedRootSession,
            expectedRepositorySessionID: expectedRepositorySessionID
        ) { service in
            await service.lifecycle(base: base, action: .move(to: locator))
        }
        guard case .committed(let changes) = resolution,
              let moved = changes.upserts.first
        else { return false }
        statusMessage = "Moved entry to \(moved.entry.dateString)"
        return true
    }

    func selectOlderSavedEntry() async {
        guard let date = olderSavedEntryDate else { return }
        await select(date: date)
    }

    func selectNewerSavedEntry() async {
        guard let date = newerSavedEntryDate else { return }
        await select(date: date)
    }

    func selectLatestSavedEntry() async {
        guard let date = latestSavedEntryDate else { return }
        await select(date: date)
    }

    func refreshPhotoPermission() async {
        guard !isRequestingPhotoPermission else { return }
        isRequestingPhotoPermission = true
        statusMessage = "Requesting Photos access..."
        let requestedPermission = await withTimeout(seconds: 14) { [mediaLibrary] in
            await mediaLibrary.requestAuthorization(timeoutSeconds: 12)
        }
        permissionState = requestedPermission ?? mediaLibrary.authorizationState()
        if requestedPermission == nil || permissionState == .notDetermined {
            statusMessage = "Photos permission prompt did not complete. Open Settings and allow Photos."
        } else {
            statusMessage = "Photos access: \(permissionState.displayName)"
        }
        isRequestingPhotoPermission = false
        await select(date: selectedDate)
    }

    /// Presents the one-time iOS Photos sheet immediately after the real app
    /// first frame. This is deliberately independent from `start()`: the
    /// system permission UI must neither wait for iCloud container discovery
    /// nor make journal startup wait for the user's response.
    func requestInitialPhotoPermissionIfNeeded() async {
        #if os(iOS)
        guard !Self.usesUITestLocalJournalRoot,
              !isRequestingPhotoPermission else { return }
        do {
            // Give SwiftUI one display turn to attach the scene before asking
            // UIKit/PhotoKit to present system consent.
            try await scheduler.sleep(nanoseconds: 180_000_000)
        } catch {
            return
        }
        guard !Task.isCancelled,
              !isRequestingPhotoPermission,
              let currentPermission = await currentPhotoPermissionWithTimeout()
        else { return }
        permissionState = currentPermission
        guard currentPermission == .notDetermined else { return }

        isRequestingPhotoPermission = true
        defer { isRequestingPhotoPermission = false }
        let requestedPermission = await withTimeout(seconds: 14) { [mediaLibrary] in
            await mediaLibrary.requestAuthorization(timeoutSeconds: 12)
        }
        permissionState = requestedPermission ?? mediaLibrary.authorizationState()
        let selectedEntryCanOwnMedia = isEditingFirstInstallDraft
            || entries.contains(where: { $0.id == selectedEntry.id })
        if permissionState.canRead,
           !isShowingTrash,
           selectedEntryCanOwnMedia {
            refreshMediaInBackgroundIfNeeded(
                for: selectedDate,
                entryID: selectedEntry.id,
                force: true
            )
        }
        #endif
    }

    @discardableResult
    func saveEntry(
        entryID: String,
        logicalEntryID: EntryID,
        date: Date,
        title: String,
        body: String,
        base: VersionedEntry?,
        recoveryRecord: JournalDraftRecoveryRecord,
        quiet: Bool = false
    ) async -> JournalEntrySaveOutcome {
        let targetDate = Calendar.current.startOfDay(for: date)
        let scheduler = scheduler
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBody = JournalEntry.bodyByRemovingLeadingTitleHeading(from: body, title: normalizedTitle)
        let snapshotEntryID = entryID.trimmingCharacters(in: .whitespacesAndNewlines)

        if let delayNanoseconds = uiTestDraftSaveDelayNanoseconds(),
           !didInjectUITestSaveDelay {
            didInjectUITestSaveDelay = true
            do {
                try await scheduler.sleep(nanoseconds: delayNanoseconds)
            } catch {
                statusMessage = "The delayed test save was cancelled. Your draft was preserved."
                return .failed
            }
        }

        if shouldInjectUITestPendingSaveSuperseded(),
           !didInjectUITestPendingSaveSuperseded,
           let base {
            didInjectUITestPendingSaveSuperseded = true
            guard let pendingExecution = await performDraftRepositoryMutation(
                "Saving entry",
                recoveryRecord: recoveryRecord,
                kind: .canonicalEntry,
                operation: { mutations in
                await mutations.saveText(
                    base: base,
                    title: normalizedTitle,
                    body: normalizedBody
                )
                }
            ) else { return .failed }
            let pendingResolution = pendingExecution.resolution
            if pendingExecution.draftRecoveryRelease == .indeterminate {
                if case .committed(let changes) = pendingResolution {
                    return .recoveryRequired(changes.upserts.first)
                }
                return .recoveryRequired(nil)
            }
            guard case .committed(let pendingChanges) = pendingResolution,
                  let pendingVersion = pendingChanges.upserts.first
            else { return .failed }
            let externalResolution = await performRepositoryMutation(
                "Applying isolated external revision"
            ) { mutations in
                await mutations.saveText(
                    base: pendingVersion,
                    title: base.entry.sidecar.title,
                    body: "External superseding revision B."
                )
            }
            guard case .committed = externalResolution else { return .failed }

            guard let operationID = pendingVersion.revision.operationID else {
                return .failed
            }
            let expectedSession = rootCoordinator.snapshot().currentSession
            recordJournalMutationState(
                .pending(operationID: operationID, label: "Saving entry")
            )
            statusMessage = "Saving entry is still being confirmed…"
            Task { @MainActor [weak self] in
                #if UI_TEST_SUPPORT
                if let self, self.shouldHoldUITestPendingTerminalAtBarrier {
                    self.isUITestPendingTerminalBarrierWaiting = true
                    await self.uiTestPendingTerminalBarrier.wait()
                    self.isUITestPendingTerminalBarrierWaiting = false
                } else {
                    do {
                        try await scheduler.sleep(
                            nanoseconds: self?.uiTestPendingTerminalDelayNanoseconds()
                                ?? 650_000_000
                        )
                    } catch {
                        return
                    }
                }
                #else
                do {
                    try await scheduler.sleep(
                        nanoseconds: self?.uiTestPendingTerminalDelayNanoseconds()
                            ?? 650_000_000
                    )
                } catch {
                    return
                }
                #endif
                guard let self,
                      self.rootCoordinator.snapshot().currentSession == expectedSession
                else { return }
                let message = "A later external revision superseded this completed save. Your draft will be preserved as a conflict copy."
                self.recordJournalMutationState(
                    .succeeded(
                        operationID: operationID,
                        label: "Saving entry"
                    )
                )
                self.statusMessage = message
                self.publishRepositoryMutationCompletion()
            }
            return .pending(
                JournalPendingEntrySave(
                    operationID: operationID,
                    logicalID: base.id
                )
            )
        }

        if shouldInjectUITestPendingRejectedSave(),
           !didInjectUITestPendingRejectedSave {
            didInjectUITestPendingRejectedSave = true
            let operationID = UUID()
            let logicalID = base?.id ?? logicalEntryID
            let expectedSession = rootCoordinator.snapshot().currentSession
            recordJournalMutationState(
                .pending(operationID: operationID, label: "Saving entry")
            )
            statusMessage = "Saving entry is still being confirmed…"
            Task { @MainActor [weak self] in
                do {
                    try await scheduler.sleep(nanoseconds: 650_000_000)
                } catch {
                    return
                }
                guard let self,
                      self.rootCoordinator.snapshot().currentSession == expectedSession
                else { return }
                let message = "The isolated test repository rejected this save. Your draft was preserved."
                self.recordJournalMutationState(
                    .failed(
                        operationID: operationID,
                        label: "Saving entry",
                        message: message
                    )
                )
                self.statusMessage = message
                self.publishRepositoryMutationCompletion()
            }
            return .pending(
                JournalPendingEntrySave(
                    operationID: operationID,
                    logicalID: logicalID
                )
            )
        }

        if shouldInjectUITestPendingRecoveryRequiredSave(),
           !didInjectUITestPendingRecoveryRequiredSave {
            didInjectUITestPendingRecoveryRequiredSave = true
            let operationID = UUID()
            let logicalID = base?.id ?? logicalEntryID
            let expectedSession = rootCoordinator.snapshot().currentSession
            recordJournalMutationState(
                .pending(operationID: operationID, label: "Saving entry")
            )
            Task { @MainActor [weak self] in
                do {
                    try await scheduler.sleep(nanoseconds: 650_000_000)
                } catch {
                    return
                }
                guard let self,
                      self.rootCoordinator.snapshot().currentSession == expectedSession
                else { return }
                let message = "The isolated save committed but its projection needs recovery."
                self.recordJournalMutationState(
                    .recoveryRequired(
                        operationID: operationID,
                        label: "Saving entry",
                        message: message
                    )
                )
                self.statusMessage = message
                self.publishRepositoryMutationCompletion()
            }
            return .pending(
                JournalPendingEntrySave(
                    operationID: operationID,
                    logicalID: logicalID
                )
            )
        }

        if shouldInjectUITestPendingConflictCopy(),
           !didInjectUITestConflictBeforeSave,
           let base {
            didInjectUITestConflictBeforeSave = true
            statusMessage = "The isolated test injected an external edit conflict."
            return .conflict(base)
        }

        if let base {
            guard base.locator.storageBasename == snapshotEntryID,
                  Calendar.current.isDate(base.entry.date, inSameDayAs: targetDate)
            else {
                statusMessage = "The editor base no longer matches this entry. Your draft was preserved."
                return .conflict(base)
            }
            guard normalizedBody != base.entry.body || normalizedTitle != base.entry.sidecar.title else {
                return .saved(base)
            }
            guard let execution = await performDraftRepositoryMutation(
                "Saving entry",
                recoveryRecord: recoveryRecord,
                kind: .canonicalEntry,
                operation: { mutations in
                await mutations.saveText(
                    base: base,
                    title: normalizedTitle,
                    body: normalizedBody
                )
                }
            ) else { return .failed }
            let resolution = execution.resolution
            if execution.draftRecoveryRelease == .indeterminate {
                if case .committed(let changes) = resolution {
                    return .recoveryRequired(changes.upserts.first)
                }
                return .recoveryRequired(nil)
            }
            switch resolution {
            case .committed(let changes):
                guard let saved = changes.upserts.first else { return .failed }
                lastSavedAt = clock.now()
                if !quiet {
                    statusMessage = "Saved \(saved.entry.dateString)"
                }
                return .saved(saved)
            case .conflict(let current):
                // Another writer (for example the background promotion of a
                // paused-edit checkpoint) already committed exactly this text.
                // That is this save's outcome, not a reason for a duplicate.
                let currentTitle = current.entry.sidecar.title
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let currentBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                    from: current.entry.body,
                    title: currentTitle
                )
                if current.id == base.id,
                   currentTitle == normalizedTitle,
                   currentBody == normalizedBody {
                    return .saved(current)
                }
                return .conflict(current)
            case .pending(let operation):
                return .pending(
                    JournalPendingEntrySave(
                        operationID: operation.operationID,
                        logicalID: operation.entryIDs.first
                    )
                )
            case .requiresSnapshot, .rejected, .failed:
                return .failed
            }
        }

        // A nil base is safe only for a genuinely new editor draft. If the
        // storage ID is already known, refusing the write avoids upgrading a
        // stale editor to the latest revision and overwriting external text.
        if !snapshotEntryID.isEmpty,
           let current = versionedState.entry(storageID: snapshotEntryID) {
            statusMessage = "This entry changed before editing began. Your draft was preserved."
            return .conflict(current)
        }
        if let current = versionedState.entry(logicalID: logicalEntryID) {
            let currentTitle = current.entry.sidecar.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currentBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: current.entry.body,
                title: currentTitle
            )
            if currentTitle == normalizedTitle, currentBody == normalizedBody {
                return .saved(current)
            }
            statusMessage = "This recovered draft already has a canonical entry with newer text. Your draft was preserved."
            return .conflict(current)
        }
        guard !normalizedTitle.isEmpty || !normalizedBody.isEmpty else {
            return .failed
        }
        let dateString = DateFormatting.dayString(from: targetDate)
        guard let execution = await performDraftRepositoryMutation(
            "Creating entry",
            recoveryRecord: recoveryRecord,
            kind: .canonicalEntry,
            operation: { mutations in
            await mutations.create(
                entryID: logicalEntryID,
                dateString: dateString,
                title: normalizedTitle,
                body: normalizedBody
            )
            }
        ) else { return .failed }
        let resolution = execution.resolution
        if execution.draftRecoveryRelease == .indeterminate {
            if case .committed(let changes) = resolution {
                return .recoveryRequired(changes.upserts.first)
            }
            return .recoveryRequired(nil)
        }
        switch resolution {
        case .committed(let changes):
            guard let saved = changes.upserts.first else { return .failed }
            lastSavedAt = clock.now()
            if shouldInjectUITestCreatePendingAfterCommit(),
               !didInjectUITestCreatePendingAfterCommit {
                didInjectUITestCreatePendingAfterCommit = true
                guard let operationID = saved.revision.operationID else {
                    return .failed
                }
                guard let expectedSession = rootCoordinator.snapshot().currentSession else {
                    return .saved(saved)
                }
                recordJournalMutationState(
                    .pending(operationID: operationID, label: "Creating entry")
                )
                pendingRepositoryReconciliationTasks[operationID] = Task { @MainActor [weak self] in
                    defer {
                        self?.pendingRepositoryReconciliationTasks.removeValue(
                            forKey: operationID
                        )
                        self?.pendingRepositoryReconciliationSuppressedTerminalIDs.remove(
                            operationID
                        )
                    }
                    var didReachTerminal = false
                    do {
                        try await scheduler.sleep(nanoseconds: 8_000_000_000)
                    } catch {
                        // Cancellation is an unknown terminal state, not a
                        // failed mutation: the create already committed.
                    }
                    if !Task.isCancelled,
                       let self,
                       self.rootCoordinator.snapshot().currentSession == expectedSession {
                        didReachTerminal = true
                        self.recordJournalMutationState(
                            .succeeded(operationID: operationID, label: "Creating entry")
                        )
                        self.publishRepositoryMutationCompletion()
                    }
                    if !didReachTerminal,
                       let self,
                       !self.pendingRepositoryReconciliationSuppressedTerminalIDs.contains(
                        operationID
                       ),
                       self.rootCoordinator.snapshot().currentSession == expectedSession {
                        self.publishSuspendedPendingRepositoryOperation(
                            operationID: operationID,
                            label: "Creating entry"
                        )
                    }
                }
                return .pending(
                    JournalPendingEntrySave(
                        operationID: operationID,
                        logicalID: saved.id
                    )
                )
            }
            if !quiet {
                statusMessage = "Saved \(saved.entry.dateString)"
            }
            return .saved(saved)
        case .conflict(let current):
            let currentTitle = current.entry.sidecar.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currentBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: current.entry.body,
                title: currentTitle
            )
            if current.id == logicalEntryID,
               currentTitle == normalizedTitle,
               currentBody == normalizedBody {
                return .saved(current)
            }
            return .conflict(current)
        case .pending(let operation):
            return .pending(
                JournalPendingEntrySave(
                    operationID: operation.operationID,
                    logicalID: operation.entryIDs.first
                )
            )
        case .requiresSnapshot, .rejected, .failed:
            return .failed
        }
    }

    func draftVersion(for entry: JournalEntry) -> VersionedEntry? {
        versionedState.entry(storageID: entry.id)
    }

    private func uiTestDraftSaveDelayNanoseconds() -> UInt64? {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL),
              let rawValue = ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS"
              ],
              let milliseconds = UInt64(rawValue)
        else { return nil }
        return min(milliseconds, 10_000) * 1_000_000
        #else
        return nil
        #endif
    }

    private func shouldInjectUITestPendingRejectedSave() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT"
        ] == "1"
        #else
        return false
        #endif
    }

    private func shouldInjectUITestPendingConflictCopy() -> Bool {
        uiTestConflictCopyPendingTerminal() != nil
    }

    private func uiTestConflictCopyPendingTerminal()
        -> UITestConflictCopyPendingTerminal? {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return nil }
        if let rawValue = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING_TERMINAL"
        ] {
            return UITestConflictCopyPendingTerminal(rawValue: rawValue)
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING"
        ] == "1" ? .succeeded : nil
        #else
        return nil
        #endif
    }

    private func uiTestConflictCopyPendingDelayNanoseconds() -> UInt64 {
        #if UI_TEST_SUPPORT
        let environment = ProcessInfo.processInfo.environment
        let rawValue = environment[
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING_DELAY_MS"
        ] ?? environment["LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS"]
        let milliseconds = rawValue.flatMap(UInt64.init) ?? 650
        return min(milliseconds, 10_000) * 1_000_000
        #else
        return 650_000_000
        #endif
    }

    private func uiTestPendingTerminalDelayNanoseconds() -> UInt64 {
        #if UI_TEST_SUPPORT
        let rawValue = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS"
        ]
        let milliseconds = rawValue.flatMap(UInt64.init) ?? 650
        return min(milliseconds, 10_000) * 1_000_000
        #else
        return 650_000_000
        #endif
    }

    private func shouldInjectUITestPendingRecoveryRequiredSave() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_RECOVERY_REQUIRED"
        ] == "1"
        #else
        return false
        #endif
    }

    private func shouldInjectUITestPendingSaveSuperseded() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE_SUPERSEDED"
        ] == "1"
        #else
        return false
        #endif
    }

    private func shouldInjectUITestCreatePendingAfterCommit() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_CREATE_PENDING_AFTER_COMMIT"
        ] == "1"
        #else
        return false
        #endif
    }

    func draftVersion(logicalID: EntryID) -> VersionedEntry? {
        versionedState.entry(logicalID: logicalID)
    }

    func mutationState(operationID: UUID) -> JournalMutationState? {
        journalMutationStatesByID[operationID]
    }

    func mutationConflict(operationID: UUID) -> VersionedEntry? {
        journalMutationConflictsByID[operationID]
    }

    func updateEditorDraftState(
        isDirty: Bool,
        rootSessionGeneration: UInt64
    ) {
        guard rootSessionGeneration == journalRootSessionGeneration else { return }
        hasUnsavedEditorDraft = isDirty
    }

    func adoptSavedEntry(_ saved: VersionedEntry) {
        guard let current = versionedState.entry(logicalID: saved.id),
              current.revision == saved.revision
        else { return }
        selectedEntry = current.entry
        selectedDate = current.entry.date
        replaceEntrySelection(with: current.entry)
        dayMedia = current.entry.sidecar.mediaRefs
        isShowingTrash = current.entry.sidecar.isTrashed
    }

    func markdownURL(for version: VersionedEntry) -> URL {
        store.markdownURL(for: version.entry)
    }

    @discardableResult
    func saveDraftRecoveryRecord(
        _ record: JournalDraftRecoveryRecord
    ) async -> Bool {
        guard !draftRecoveryRequiresRestart,
              record.rootID == journalRepositoryRootID,
              let recoveryStore = draftRecoveryStore
        else { return false }
        if shouldInjectUITestDraftRecoverySaveFailure() {
            setDraftRecoveryHealth(
                .failed(
                message: "Local draft recovery could not be updated."
                )
            )
            publishDraftRecoveryChange()
            statusMessage = "Local draft recovery could not be updated. Keep the editor open and try saving again."
            return false
        }
        let result = await Task.detached(priority: .utility) {
            Result { try recoveryStore.save(record) }
        }.value
        guard journalRepositoryRootID == record.rootID,
              draftRecoveryStore === recoveryStore
        else { return false }
        switch result {
        case .success(let disposition):
            if case .discarded(let latestGeneration) = disposition {
                draftRecoveryRecords.removeAll {
                    $0.editorInstanceID == record.editorInstanceID
                        && $0.generation <= latestGeneration
                }
                setDraftRecoveryHealth(
                    .ready(recordCount: draftRecoveryRecords.count)
                )
                publishDraftRecoveryChange()
                statusMessage = "This draft was discarded in another window. Its stale save was blocked."
                return false
            } else if case .ignoredStale = disposition {
                let latestResult = await Task.detached(priority: .utility) {
                    Result {
                        try recoveryStore.load(
                            editorInstanceID: record.editorInstanceID
                        )
                    }
                }.value
                if case .success(let latest?) = latestResult {
                    upsertDraftRecoveryRecord(latest)
                } else {
                    setDraftRecoveryHealth(
                        .failed(
                            message: "Local draft recovery could not verify its latest generation."
                        )
                    )
                    publishDraftRecoveryChange()
                    return false
                }
            } else {
                upsertDraftRecoveryRecord(record)
            }
            await waitAtUITestDraftRecoveryReturnBarrierIfNeeded()
            return !Task.isCancelled
        case .failure(let error):
            if error as? JournalDraftRecoveryError == .unsafeStorage {
                requireDraftRecoveryRestart(
                    "Local draft recovery entered a fail-closed state. Restart Daypost before saving again."
                )
            } else {
                setDraftRecoveryHealth(
                    .failed(
                        message: "Local draft recovery could not be updated."
                    )
                )
            }
            publishDraftRecoveryChange()
            statusMessage = draftRecoveryRequiresRestart
                ? "Restart Daypost before saving this draft again."
                : "Local draft recovery could not be updated. Keep the editor open and try saving again."
            return false
        }
    }

    private func shouldInjectUITestDraftRecoverySaveFailure() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_SAVE_FAILURE"
        ] == "1"
        #else
        return false
        #endif
    }

    private func shouldInjectUITestDraftLeaseIndeterminate() -> Bool {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else {
            return false
        }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DRAFT_LEASE_INDETERMINATE"
        ] == "1"
        #else
        return false
        #endif
    }

    private func uiTestDraftRecoveryRemoveDelayNanoseconds() -> UInt64? {
        #if UI_TEST_SUPPORT
        guard Self.isIsolatedUITestJournalRoot(store.rootURL),
              let rawDelay = ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_REMOVE_DELAY_MS"
              ],
              let delayMilliseconds = UInt64(rawDelay)
        else { return nil }
        return min(delayMilliseconds, 10_000) * 1_000_000
        #else
        return nil
        #endif
    }

    private func waitAtUITestDraftRecoveryReturnBarrierIfNeeded() async {
        guard shouldExposeUITestDraftRecoveryBarrierControl,
              !didEnterUITestDraftRecoveryReturnBarrier
        else { return }
        didEnterUITestDraftRecoveryReturnBarrier = true
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                uiTestDraftRecoveryBarrierContinuation = continuation
                isUITestDraftRecoveryBarrierWaiting = true
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseUITestDraftRecoveryBarrier()
            }
        }
    }

    /// A checkpoint whose entry exists nowhere in this journal any more (for
    /// example deleted on another device). No editor owns it, so the open
    /// editor offers it, labelled, instead of hiding it forever. Answered only
    /// once the projection is complete, so an entry that has not streamed in
    /// yet is never mistaken for a missing one.
    func orphanedDraftRecoveryRecord() -> JournalDraftRecoveryRecord? {
        guard let rootID = journalRepositoryRootID else { return nil }
        if Self.shouldStreamICloudEntries(from: store.rootURL) {
            let isHydrated = iCloudTextHydrationTotal > 0
                ? iCloudTextHydrationCompleted >= iCloudTextHydrationTotal
                : iCloudActiveInventoryStorageIDs.isEmpty
                    && iCloudTrashInventoryStorageIDs.isEmpty
            guard didReceiveCompleteICloudInventory, isHydrated else {
                return nil
            }
        }
        return draftRecoveryRecords.first { record in
            guard record.rootID == rootID,
                  !record.marksCleanBaseline,
                  !record.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !record.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  versionedState.entry(
                    logicalID: EntryID.recoveryConflictCopy(
                        editorInstanceID: record.editorInstanceID
                    )
                  ) == nil
            else { return false }
            guard let entryID = record.entryID else { return true }
            return versionedState.entry(logicalID: entryID) == nil
                && !isFirstInstallDraft(entryID: entryID)
        }
    }

    @discardableResult
    func removeDraftRecoveryRecord(
        editorInstanceID: UUID,
        throughGeneration: UInt64,
        expectedRootID: JournalRootID
    ) async -> Bool {
        guard !draftRecoveryRequiresRestart,
              journalRepositoryRootID == expectedRootID,
              let recoveryStore = draftRecoveryStore
        else { return false }
        if let delayNanoseconds = uiTestDraftRecoveryRemoveDelayNanoseconds() {
            do {
                try await scheduler.sleep(nanoseconds: delayNanoseconds)
            } catch {
                return false
            }
        }
        guard journalRepositoryRootID == expectedRootID,
              draftRecoveryStore === recoveryStore
        else { return false }
        let result = await Task.detached(priority: .utility) {
            Result {
                try recoveryStore.remove(
                    editorInstanceID: editorInstanceID,
                    throughGeneration: throughGeneration
                )
            }
        }.value
        guard journalRepositoryRootID == expectedRootID,
              draftRecoveryStore === recoveryStore
        else { return false }
        switch result {
        case .success:
            // `false` means no matching file remained, not that cleanup
            // failed. The store still durably advanced its removal floor, so
            // clear any stale in-memory projection and report terminal success.
            draftRecoveryRecords.removeAll {
                $0.editorInstanceID == editorInstanceID
                    && $0.generation <= throughGeneration
            }
            setDraftRecoveryHealth(
                .ready(recordCount: draftRecoveryRecords.count)
            )
            publishDraftRecoveryChange()
            return true
        case .failure(let error):
            if error as? JournalDraftRecoveryError == .unsafeStorage {
                requireDraftRecoveryRestart(
                    "Local draft recovery entered a fail-closed state. Restart Daypost before saving again."
                )
            } else {
                setDraftRecoveryHealth(
                    .failed(
                        message: "Local draft recovery cleanup could not be verified."
                    )
                )
            }
            publishDraftRecoveryChange()
            return false
        }
    }

    private func upsertDraftRecoveryRecord(_ record: JournalDraftRecoveryRecord) {
        if let index = draftRecoveryRecords.firstIndex(where: {
            $0.editorInstanceID == record.editorInstanceID
        }) {
            guard draftRecoveryRecords[index].generation <= record.generation else { return }
            draftRecoveryRecords[index] = record
        } else {
            draftRecoveryRecords.append(record)
        }
        draftRecoveryRecords.sort {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.editorInstanceID.uuidString < $1.editorInstanceID.uuidString
        }
        setDraftRecoveryHealth(
            .ready(recordCount: draftRecoveryRecords.count)
        )
        publishDraftRecoveryChange()
    }

    private func setDraftRecoveryHealth(_ health: DraftRecoveryHealth) {
        guard !draftRecoveryRequiresRestart else { return }
        draftRecoveryHealth = health
    }

    private func requireDraftRecoveryRestart(_ message: String) {
        draftRecoveryHealth = .requiresRestart(message: message)
    }

    private func publishDraftRecoveryChange() {
        if draftRecoveryChangeGeneration < UInt64.max {
            draftRecoveryChangeGeneration += 1
        }
    }

    @discardableResult
    func saveConflictCopy(
        conflictEntryID: EntryID,
        date: Date,
        title: String,
        body: String,
        knownBase: VersionedEntry? = nil,
        recoveryRecord: JournalDraftRecoveryRecord
    ) async -> JournalConflictCopySaveOutcome {
        let targetDate = Calendar.current.startOfDay(for: date)
        let scheduler = scheduler
        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
            from: body,
            title: normalizedTitle
        )
        if let injectedTerminal = uiTestConflictCopyPendingTerminal(),
           injectedTerminal != .succeeded,
           !didInjectUITestPendingConflictCopy {
            didInjectUITestPendingConflictCopy = true
            let operationID = UUID()
            let expectedSession = rootCoordinator.snapshot().currentSession
            let delayNanoseconds = uiTestConflictCopyPendingDelayNanoseconds()
            recordJournalMutationState(
                .pending(operationID: operationID, label: "Saving conflict copy")
            )
            statusMessage = "Saving conflict copy is still being confirmed…"
            Task { @MainActor [weak self] in
                do {
                    try await scheduler.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
                guard let self,
                      self.rootCoordinator.snapshot().currentSession == expectedSession
                else { return }
                let message: String
                switch injectedTerminal {
                case .rejected:
                    message = "The isolated conflict-copy save was rejected. The recovery draft was preserved."
                    self.recordJournalMutationState(
                        .failed(
                            operationID: operationID,
                            label: "Saving conflict copy",
                            message: message
                        )
                    )
                case .recoveryRequired:
                    message = "Conflict-copy confirmation needs recovery. The recovery draft was preserved."
                    self.recordJournalMutationState(
                        .recoveryRequired(
                            operationID: operationID,
                            label: "Saving conflict copy",
                            message: message
                        )
                    )
                case .succeeded:
                    return
                }
                self.statusMessage = message
                self.publishRepositoryMutationCompletion()
            }
            return .pending(
                JournalPendingEntrySave(
                    operationID: operationID,
                    logicalID: conflictEntryID
                )
            )
        }
        let execution: JournalRepositoryMutationExecution?
        let existingBase = versionedState.entry(logicalID: conflictEntryID)
        if let base = existingBase {
            guard Calendar.current.isDate(base.entry.date, inSameDayAs: targetDate) else {
                statusMessage = "The stable conflict copy has an unexpected date and was left untouched."
                return .failed
            }
            let currentTitle = base.entry.sidecar.title
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let currentBody = JournalEntry.bodyByRemovingLeadingTitleHeading(
                from: base.entry.body,
                title: currentTitle
            )
            if currentTitle == normalizedTitle, currentBody == normalizedBody {
                let url = store.markdownURL(for: base.entry)
                statusMessage = "Conflict copy already saved: \(url.lastPathComponent)"
                return .saved(url)
            }
            guard let knownBase,
                  knownBase.id == conflictEntryID,
                  knownBase.revision == base.revision
            else {
                statusMessage = "The stable conflict copy changed outside this editor. It was left untouched and the recovery draft was preserved."
                return .failed
            }
            execution = await performDraftRepositoryMutation(
                "Updating conflict copy",
                recoveryRecord: recoveryRecord,
                kind: .conflictCopy
            ) { service in
                await service.saveText(
                    base: base,
                    title: normalizedTitle,
                    body: normalizedBody
                )
            }
        } else {
            let dateString = DateFormatting.dayString(from: targetDate)
            execution = await performDraftRepositoryMutation(
                "Saving conflict copy",
                recoveryRecord: recoveryRecord,
                kind: .conflictCopy
            ) { service in
                await service.create(
                    entryID: conflictEntryID,
                    dateString: dateString,
                    title: normalizedTitle,
                    body: normalizedBody
                )
            }
        }
        guard let execution else { return .failed }
        let resolution = execution.resolution
        if existingBase == nil {
            switch resolution {
            case .committed, .pending:
                await fileCopyInSourceJournal(
                    copyID: conflictEntryID,
                    sourceMembershipKey: recoveryRecord.entryID?.description
                )
            default:
                break
            }
        }
        if execution.draftRecoveryRelease == .indeterminate {
            if case .committed(let changes) = resolution,
               let saved = changes.upserts.first {
                return .recoveryRequired(store.markdownURL(for: saved.entry))
            }
            return .recoveryRequired(nil)
        }
        if case .pending(let operation) = resolution {
            return .pending(
                JournalPendingEntrySave(
                    operationID: operation.operationID,
                    logicalID: operation.entryIDs.first
                )
            )
        }
        guard case .committed(let changes) = resolution,
              let saved = changes.upserts.first
        else { return .failed }
        if uiTestConflictCopyPendingTerminal() == .succeeded,
           !didInjectUITestPendingConflictCopy {
            didInjectUITestPendingConflictCopy = true
            guard let operationID = saved.revision.operationID else {
                return .failed
            }
            let expectedSession = rootCoordinator.snapshot().currentSession
            let delayNanoseconds = uiTestConflictCopyPendingDelayNanoseconds()
            recordJournalMutationState(
                .pending(operationID: operationID, label: "Saving conflict copy")
            )
            Task { @MainActor [weak self] in
                do {
                    try await scheduler.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
                guard let self,
                      self.rootCoordinator.snapshot().currentSession == expectedSession
                else { return }
                self.recordJournalMutationState(
                    .succeeded(
                        operationID: operationID,
                        label: "Saving conflict copy"
                    )
                )
                self.publishRepositoryMutationCompletion()
            }
            return .pending(
                JournalPendingEntrySave(
                    operationID: operationID,
                    logicalID: saved.id
                )
            )
        }
        let url = store.markdownURL(for: saved.entry)
        statusMessage = existingBase == nil
            ? "This entry changed elsewhere. Your draft was saved as a separate entry."
            : "Updated the separate copy of your draft."
        return .saved(url)
    }

    @discardableResult
    func saveTemplate(id: JournalTemplate.ID?, title: String, body: String) async -> Bool {
        let template = JournalTemplate(
            id: id ?? UUID(),
            title: title,
            body: body
        )
        guard template.isUsable else {
            statusMessage = "Template needs a title and body"
            return false
        }
        let store = store
        do {
            customTemplates = try await runJournalMutation(
                "Saving template",
                store: store,
                pendingAfterSeconds: 5
            ) {
                try store.upsertTemplate(template)
            }
            statusMessage = "Saved template: \(template.title)"
            return true
        } catch {
            statusMessage = error.userSafeDescription
            return false
        }
    }

    func deleteTemplate(_ template: JournalTemplate) async {
        let store = store
        do {
            customTemplates = try await runJournalMutation(
                "Deleting template",
                store: store,
                pendingAfterSeconds: 5
            ) {
                try store.deleteTemplate(id: template.id)
            }
            statusMessage = "Deleted template: \(template.title)"
        } catch {
            statusMessage = error.userSafeDescription
        }
    }

    @discardableResult
    func saveLocationName(clusterKey: String, name: String) async -> Bool {
        let locationName = JournalLocationName(clusterKey: clusterKey, name: name)
        guard !locationName.clusterKey.isEmpty else {
            statusMessage = "Place is missing a location key"
            return false
        }
        let store = store
        do {
            locationNames = try await runJournalMutation(
                "Saving place name",
                store: store,
                pendingAfterSeconds: 5
            ) {
                try store.upsertLocationName(locationName)
            }
            statusMessage = locationName.isUsable
                ? "Saved place: \(locationName.name)"
                : "Cleared place name"
            return true
        } catch {
            statusMessage = error.userSafeDescription
            return false
        }
    }

    func deleteLocationName(clusterKey: String) async {
        let store = store
        do {
            locationNames = try await runJournalMutation(
                "Deleting place name",
                store: store,
                pendingAfterSeconds: 5
            ) {
                try store.deleteLocationName(clusterKey: clusterKey)
            }
            statusMessage = "Deleted place name"
        } catch {
            statusMessage = error.userSafeDescription
        }
    }

    func setSelectedEntryStarred(_ isStarred: Bool) {
        let storageID = selectedEntry.id
        guard let target = entryMutationTarget(storageID: storageID) else {
            statusMessage = "Save this entry before starring it."
            return
        }
        Task {
            await applyUITestSelectedEntryMutationDelayIfNeeded()
            await setEntryStarred(isStarred, target: target)
        }
    }

    func setEntryStarred(_ isStarred: Bool, date: Date) async {
        let targetDate = Calendar.current.startOfDay(for: date)
        if Calendar.current.isDate(targetDate, inSameDayAs: selectedDate), !isShowingTrash {
            setSelectedEntryStarred(isStarred)
            return
        }

        guard let base = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        }), let target = entryMutationTarget(storageID: base.locator.storageBasename) else {
            statusMessage = "No saved entry exists for this date."
            return
        }
        await setEntryStarred(isStarred, target: target)
    }

    func setEntryStarred(_ isStarred: Bool, entry: JournalEntry) async {
        if entry.id == selectedEntry.id, !isShowingTrash {
            setSelectedEntryStarred(isStarred)
            return
        }

        await setEntryStarred(isStarred, storageID: entry.id)
    }

    func setMountedEntryStarred(
        _ isStarred: Bool,
        target: MountedEntryLifecycleTarget
    ) async {
        guard isCurrentMountedLifecycleTarget(target),
              let logicalID = target.logicalID,
              let mutationTarget = entryMutationTarget(storageID: target.storageID),
              mutationTarget.logicalID == logicalID else {
            statusMessage = "This entry changed while the menu was open."
            return
        }
        await setEntryStarred(isStarred, target: mutationTarget)
    }

    private func setEntryStarred(_ isStarred: Bool, storageID: String) async {
        guard let target = entryMutationTarget(storageID: storageID) else {
            statusMessage = "The entry is no longer available."
            return
        }
        await setEntryStarred(isStarred, target: target)
    }

    private func setEntryStarred(_ isStarred: Bool, target: EntryMutationTarget) async {
        guard !hasUnsavedEditorDraft else {
            statusMessage = "Save the current text draft before changing entry metadata."
            return
        }
        let label = isStarred ? "Starring entry" : "Unstarring entry"
        let resolution = await performRepositoryMutation(
            label,
            expectedRootSession: target.rootSession,
            expectedRepositorySessionID: target.repositorySessionID,
            requiresCleanEditorDraft: true,
            usesUITestMetadataAdmissionBarrier: true
        ) { mutations in
            await mutations.setStarred(base: target.base, isStarred: isStarred)
        }
        if case .committed = resolution {
            statusMessage = isStarred ? "Starred entry" : "Unstarred entry"
        }
    }

    private func updateFirstInstallDraftTrashState(
        _ record: JournalFirstInstallDraftRecord,
        isTrashed: Bool
    ) async -> JournalFirstInstallDraftRecord? {
        let store = firstInstallDraftStore
        let updatedAt = clock.now()
        let updated = await Task.detached(priority: .userInitiated) {
            try? store.update(
                entryID: record.entryID,
                date: record.date,
                isTrashed: isTrashed,
                preservingCanonicalCommit: record.canonicalCommit,
                updatedAt: updatedAt
            )
        }.value
        guard let updated else {
            statusMessage = "This entry could not be updated in local Trash."
            return nil
        }
        if let index = firstInstallDrafts.firstIndex(where: {
            $0.entryID == updated.entryID
        }) {
            guard firstInstallDrafts[index].generation <= updated.generation else {
                return firstInstallDrafts[index]
            }
            firstInstallDrafts[index] = updated
        } else {
            firstInstallDrafts.append(updated)
        }
        firstInstallDrafts.sort { $0.updatedAt > $1.updatedAt }
        scheduleFirstInstallDraftPromotionIfNeeded()
        return updated
    }

    private func moveFirstInstallDraftToTrash(
        _ record: JournalFirstInstallDraftRecord
    ) async {
        guard !record.isTrashed else { return }
        let previousEntries = filteredEntries
        let wasSelected = selectedEntry.id == record.entryID.description
        guard await updateFirstInstallDraftTrashState(
            record,
            isTrashed: true
        ) != nil else { return }

        isShowingTrash = false
        selectedEntryIDs.remove(record.entryID.description)
        if wasSelected {
            selectedFirstInstallDraftID = nil
            if let replacement = Self.replacementEntry(
                afterRemoving: record.entryID.description,
                previousEntries: previousEntries,
                activeEntries: filteredEntries
            ) {
                await select(entry: replacement, refreshMedia: false)
            } else {
                selectedEntry = JournalEntry(date: clock.now())
                clearEntrySelection()
                selectedDate = selectedEntry.date
                dayMedia = []
            }
        }
        statusMessage = "Moved \(DateFormatting.dayString(from: record.date)) to Trash"
    }

    private func restoreFirstInstallDraftFromTrash(
        _ record: JournalFirstInstallDraftRecord
    ) async {
        guard record.isTrashed,
              let restored = await updateFirstInstallDraftTrashState(
                  record,
                  isTrashed: false
              ) else { return }
        selectFirstInstallDraft(restored)
        statusMessage = "Restored \(DateFormatting.dayString(from: restored.date))"
    }

    @discardableResult
    private func permanentlyDeleteFirstInstallDraft(
        _ record: JournalFirstInstallDraftRecord
    ) async -> Bool {
        guard await recordFirstInstallDraftCloudRemoval(record) else {
            statusMessage = "This draft could not yet be removed from iCloud. Try again."
            return false
        }
        let store = firstInstallDraftStore
        let disposition = await Task.detached(priority: .userInitiated) {
            try? store.remove(
                entryID: record.entryID,
                throughGeneration: record.generation
            )
        }.value
        guard let disposition else {
            statusMessage = "This local Trash entry could not be deleted."
            return false
        }
        switch disposition {
        case .removed, .missing:
            firstInstallDrafts.removeAll {
                $0.entryID == record.entryID
                    && $0.generation <= record.generation
            }
            return true
        case .retainedNewer:
            let records = await Task.detached(priority: .userInitiated) {
                try? store.loadAll()
            }.value
            if let records {
                firstInstallDrafts = JournalFirstInstallDraftStore.merging(
                    records,
                    into: firstInstallDrafts
                )
            }
            statusMessage = "This entry changed while it was being deleted. Try again."
            return false
        }
    }

    private func trashTargetEntryIDs(for entry: JournalEntry) -> [String] {
        let activeIDs = Set(entries.map(\.id))
        if selectedEntryIDs.contains(entry.id), selectedEntryIDs.count > 1 {
            return filteredEntries
                .map(\.id)
                .filter { selectedEntryIDs.contains($0) && activeIDs.contains($0) }
        }
        return [entry.id]
    }

    /// Capture a lifecycle target while the originating menu is still bound
    /// to its journal session. Callers retain this value across confirmation
    /// dialogs instead of resolving a same-named entry from a later root.
    func mountedLifecycleTarget(for entry: JournalEntry) -> MountedEntryLifecycleTarget {
        lifecycleTarget(for: entry)
    }

    func mountedMediaEntryContext(for entry: JournalEntry) -> MountedMediaEntryContext {
        let selectedLogicalID = versionedState.logicalID(
            storageID: selectedEntry.id
        )
        let entryLogicalID = versionedState.logicalID(storageID: entry.id)
        let isCurrentSelectedEntry = selectedEntry.id == entry.id
            || (selectedLogicalID != nil && selectedLogicalID == entryLogicalID)
        let contextualDayMedia = isCurrentSelectedEntry
            && Calendar.current.isDate(selectedDate, inSameDayAs: entry.date)
                ? dayMedia
                : entry.sidecar.mediaRefs
        return MountedMediaEntryContext(
            entry: entry,
            dayMedia: contextualDayMedia,
            target: lifecycleTarget(for: entry)
        )
    }

    func mountedMediaPreviewPresentation(
        for ref: MediaRef,
        entry: JournalEntry
    ) -> MountedMediaPreviewPresentation {
        MountedMediaPreviewPresentation(
            ref: ref,
            entryContext: mountedMediaEntryContext(for: entry)
        )
    }

    func capturedContextTrashLifecycleTargets(
        anchor entry: JournalEntry
    ) -> [MountedEntryLifecycleTarget] {
        lifecycleTargets(
            storageIDs: trashTargetEntryIDs(for: entry),
            candidates: entries + [entry]
        )
    }

    func capturedSelectedActiveLifecycleTargets() -> [MountedEntryLifecycleTarget] {
        let activeIDs = Set(filteredEntries.map(\.id))
        let selectedIDs = selectedEntryIDs.intersection(activeIDs)
        let targetIDs: [String]
        if selectedIDs.isEmpty {
            targetIDs = activeIDs.contains(selectedEntry.id) ? [selectedEntry.id] : []
        } else {
            targetIDs = filteredEntries.map(\.id).filter { selectedIDs.contains($0) }
        }
        return lifecycleTargets(storageIDs: targetIDs, candidates: filteredEntries)
    }

    func capturedSelectedTrashLifecycleTargets() -> [MountedEntryLifecycleTarget] {
        lifecycleTargets(
            storageIDs: selectedTrashTargetEntryIDs(),
            candidates: filteredTrashEntries
        )
    }

    private func lifecycleTargets(
        storageIDs: [String],
        candidates: [JournalEntry]
    ) -> [MountedEntryLifecycleTarget] {
        var entriesByID: [String: JournalEntry] = [:]
        for entry in candidates where entriesByID[entry.id] == nil {
            entriesByID[entry.id] = entry
        }
        return dictOrderedUnique(storageIDs).compactMap { storageID in
            entriesByID[storageID].map(lifecycleTarget(for:))
        }
    }

    private func canMoveCapturedEntriesToTrash(
        _ targets: [MountedEntryLifecycleTarget]
    ) -> Bool {
        guard !targets.isEmpty,
              Set(targets.map(\.storageID)).count == targets.count,
              targets.allSatisfy(isCurrentMountedLifecycleTarget) else {
            return false
        }
        let localTargetCount = targets.filter { target in
            firstInstallDrafts.contains {
                !$0.isTrashed && $0.entryID.description == target.storageID
            }
        }.count
        if localTargetCount > 0 {
            return targets.count == 1 && localTargetCount == 1
        }
        guard canMutateJournal, !hasUnsavedEditorDraft else { return false }
        return targets.allSatisfy { target in
            guard let base = versionedState.entry(storageID: target.storageID) else {
                return false
            }
            return !base.entry.sidecar.isTrashed
        }
    }

    private func canMutateCapturedTrashEntries(
        _ targets: [MountedEntryLifecycleTarget]
    ) -> Bool {
        guard !targets.isEmpty,
              Set(targets.map(\.storageID)).count == targets.count,
              targets.allSatisfy(isCurrentMountedLifecycleTarget) else {
            return false
        }
        let localTargetCount = targets.filter { target in
            firstInstallDrafts.contains {
                $0.isTrashed && $0.entryID.description == target.storageID
            }
        }.count
        if localTargetCount > 0 {
            return targets.count == 1 && localTargetCount == 1
        }
        guard canMutateJournal, !hasUnsavedEditorDraft else { return false }
        return targets.allSatisfy { target in
            versionedState.entry(storageID: target.storageID)?.entry.sidecar.isTrashed == true
        }
    }

    func contextTrashLabel(for entry: JournalEntry) -> String {
        let count = trashTargetEntryIDs(for: entry).count
        return count > 1 ? "Move \(count) Entries to Trash" : "Move to Trash"
    }

    func canMoveContextEntriesToTrash(anchor entry: JournalEntry) -> Bool {
        canMoveCapturedEntriesToTrash(
            capturedContextTrashLifecycleTargets(anchor: entry)
        )
    }

    func moveSelectedEntryToTrash() async {
        _ = await moveMountedEntriesToTrash(capturedSelectedActiveLifecycleTargets())
    }

    func moveContextEntriesToTrash(anchor entry: JournalEntry) async {
        _ = await moveMountedEntriesToTrash(
            capturedContextTrashLifecycleTargets(anchor: entry)
        )
    }

    @discardableResult
    func requestMoveMountedEntriesToTrash(
        _ targets: [MountedEntryLifecycleTarget]
    ) async -> Bool {
        trashFailureNotice = nil
        guard !targets.isEmpty,
              targets.allSatisfy(isCurrentMountedLifecycleTarget) else {
            statusMessage = "This entry changed while the swipe action was open."
            return false
        }
        if canMoveCapturedEntriesToTrash(targets) {
            return await moveMountedEntriesToTrash(targets)
        }
        let missingCanonicalTargets = targets.filter {
            versionedState.entry(storageID: $0.storageID) == nil
        }
        if !missingCanonicalTargets.isEmpty {
            missingCanonicalTargets.forEach {
                prioritizePendingLocalEntry($0.storageID)
            }
            statusMessage = "Finish downloading this entry before moving it to Trash."
            trashFailureNotice = statusMessage
            return false
        }
        if hasUnsavedEditorDraft {
            trashFailureNotice = "Save the current text draft before moving an entry to Trash."
            statusMessage = trashFailureNotice ?? statusMessage
            return false
        }
        // Writing may still be starting (launch, returning to the app, a
        // writer swap). Wait for it, as creating an entry does, instead of
        // failing the swipe on the spot.
        statusMessage = "Preparing this journal for a safe Trash move…"
        let isReady = await prepareForUserInitiatedWrite()
        guard targets.allSatisfy(isCurrentMountedLifecycleTarget),
              isReady,
              canMoveCapturedEntriesToTrash(targets) else {
            let reason = repositoryWriterAvailability.unavailableReason
            trashFailureNotice = reason
                ?? "iCloud is still connecting this journal. Try again in a moment."
            statusMessage = trashFailureNotice ?? statusMessage
            return false
        }
        return await moveMountedEntriesToTrash(targets)
    }

    @discardableResult
    func moveMountedEntriesToTrash(
        _ targets: [MountedEntryLifecycleTarget]
    ) async -> Bool {
        guard canMoveCapturedEntriesToTrash(targets) else {
            statusMessage = "The selected entries changed while the menu was open."
            return false
        }
        if targets.count == 1,
           let target = targets.first,
           let localDraft = firstInstallDrafts.first(where: {
               !$0.isTrashed && $0.entryID.description == target.storageID
           }) {
            guard canLeaveCurrentEditorDraft() else { return false }
            await moveFirstInstallDraftToTrash(localDraft)
            return firstInstallDrafts.contains {
                $0.isTrashed && $0.entryID.description == target.storageID
            }
        }
        return await moveEntriesToTrash(ids: targets.map(\.storageID))
    }

    /// Detail chrome always names one mounted entry. A root/generation token
    /// prevents a delayed confirmation from targeting a same-named entry in a
    /// replacement journal, and the explicit storage ID prevents an earlier
    /// Mac list multi-selection from widening the singular action.
    @discardableResult
    func moveMountedEntryToTrash(
        _ target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard isCurrentMountedLifecycleTarget(target) else {
            statusMessage = "This entry changed while the menu was open."
            return false
        }
        if let localDraft = firstInstallDrafts.first(where: {
            !$0.isTrashed && $0.entryID.description == target.storageID
        }) {
            guard canLeaveCurrentEditorDraft() else { return false }
            await moveFirstInstallDraftToTrash(localDraft)
            return firstInstallDrafts.contains {
                $0.isTrashed && $0.entryID.description == target.storageID
            }
        }
        let existedBefore = entries.contains { $0.id == target.storageID }
        guard existedBefore else { return false }
        await moveEntriesToTrash(ids: [target.storageID])
        return !entries.contains { $0.id == target.storageID }
            && !firstInstallDrafts.contains {
                !$0.isTrashed && $0.entryID.description == target.storageID
            }
    }

    @discardableResult
    private func moveEntriesToTrash(ids entryIDs: [String]) async -> Bool {
        let targetEntryIDs = Array(dictOrderedUnique(entryIDs)).filter { id in
            entries.contains { $0.id == id }
        }
        guard !targetEntryIDs.isEmpty else { return false }
        if targetEntryIDs.contains(selectedEntry.id), !canLeaveCurrentEditorDraft() {
            return false
        }
        let targetEntryIDSet = Set(targetEntryIDs)
        let previousEntries = filteredEntries
        let shouldReplaceSelection = targetEntryIDSet.contains(selectedEntry.id)
        let bases = targetEntryIDs.compactMap { versionedState.entry(storageID: $0) }
        guard bases.count == targetEntryIDs.count else {
            statusMessage = "One or more entries changed. Refresh and try again."
            return false
        }
        optimisticallyTrashedStorageIDs.formUnion(targetEntryIDSet)
        var keepsRowsHidden = false
        defer {
            if keepsRowsHidden {
                // In doubt: the move is being confirmed in the background.
                Task { @MainActor [weak self] in
                    try? await self?.scheduler.sleep(nanoseconds: 20_000_000_000)
                    self?.optimisticallyTrashedStorageIDs.subtract(targetEntryIDSet)
                }
            } else {
                optimisticallyTrashedStorageIDs.subtract(targetEntryIDSet)
            }
        }
        let resolution = await performRepositoryMutation("Moving entries to Trash") { service in
            await service.batchLifecycle(bases: bases, action: .moveToTrash)
        }
        if case .pending = resolution {
            // The move was sent and is being confirmed in the background;
            // reporting a failure here made entries vanish after an error.
            statusMessage = "Moving to Trash… finishing in the background."
            keepsRowsHidden = true
            return true
        }
        guard case .committed(let changes) = resolution else { return false }
        isShowingTrash = false
        if shouldReplaceSelection {
            if let replacementEntry = Self.replacementEntry(
                afterRemoving: targetEntryIDSet,
                previousEntries: previousEntries,
                activeEntries: entries
            ) {
                await select(entry: replacementEntry)
            } else {
                selectedEntry = JournalEntry(date: clock.now())
                clearEntrySelection()
                selectedDate = selectedEntry.date
                dayMedia = []
            }
        } else {
            selectedEntryIDs.subtract(targetEntryIDSet)
        }
        let trashedEntries = changes.upserts.map(\.entry)
        statusMessage = trashedEntries.count > 1
            ? "Moved \(trashedEntries.count) entries to Trash"
            : "Moved \(trashedEntries.first?.dateString ?? "entry") to Trash"
        return true
    }

    func moveEntryToTrash(date: Date) async {
        let targetDate = Calendar.current.startOfDay(for: date)
        if Calendar.current.isDate(targetDate, inSameDayAs: selectedDate), !isShowingTrash {
            await moveSelectedEntryToTrash()
            return
        }

        guard let base = versionedState.active.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        }) else { return }
        await moveEntryToTrash(base)
    }

    func moveEntryToTrash(_ entry: JournalEntry) async {
        if !isShowingTrash {
            if let localDraft = firstInstallDrafts.first(where: {
                !$0.isTrashed && $0.entryID.description == entry.id
            }) {
                await moveFirstInstallDraftToTrash(localDraft)
                return
            }
            await moveContextEntriesToTrash(anchor: entry)
            return
        }

        guard let base = versionedState.entry(storageID: entry.id) else { return }
        await moveEntryToTrash(base)
    }

    private func moveEntryToTrash(_ base: VersionedEntry) async {
        let resolution = await performRepositoryMutation("Moving entry to Trash") { service in
            await service.lifecycle(base: base, action: .moveToTrash)
        }
        if case .committed(let changes) = resolution,
           let trashed = changes.upserts.first?.entry {
            statusMessage = "Moved \(trashed.dateString) to Trash"
        }
    }

    private func dictOrderedUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }

    private func selectedTrashTargetEntryIDs() -> [String] {
        let trashIDs = Set(filteredTrashEntries.map(\.id))
        let selectedIDs = selectedEntryIDs.intersection(trashIDs)
        if selectedIDs.isEmpty {
            return trashIDs.contains(selectedEntry.id) ? [selectedEntry.id] : []
        }
        return filteredTrashEntries.map(\.id).filter { selectedIDs.contains($0) }
    }

    func restoreSelectedEntryFromTrash() async {
        _ = await restoreMountedEntriesFromTrash(capturedSelectedTrashLifecycleTargets())
    }

    @discardableResult
    func restoreMountedEntriesFromTrash(
        _ targets: [MountedEntryLifecycleTarget]
    ) async -> Bool {
        guard canMutateCapturedTrashEntries(targets) else {
            statusMessage = "The selected Trash entries changed while the menu was open."
            return false
        }
        let targetEntryIDs = targets.map(\.storageID)
        if targets.count == 1,
           let targetID = targetEntryIDs.first,
           let localDraft = firstInstallDrafts.first(where: {
               $0.isTrashed && $0.entryID.description == targetID
           }) {
            await restoreFirstInstallDraftFromTrash(localDraft)
            return firstInstallDrafts.contains {
                !$0.isTrashed && $0.entryID.description == targetID
            }
        }
        let bases = targetEntryIDs.compactMap { versionedState.entry(storageID: $0) }
        guard bases.count == targetEntryIDs.count else { return false }
        let resolution = await performRepositoryMutation("Restoring entries") { service in
            await service.batchLifecycle(bases: bases, action: .restoreFromTrash)
        }
        guard case .committed(let changes) = resolution else { return false }
        let restoredEntries = changes.upserts.map(\.entry)
        if let restoredEntry = restoredEntries.first {
            selectedEntry = restoredEntry
            replaceEntrySelection(with: restoredEntry)
            dayMedia = restoredEntry.sidecar.mediaRefs
            selectedDate = restoredEntry.date
            isShowingTrash = false
        } else {
            clearEntrySelection()
        }
        statusMessage = restoredEntries.count > 1
            ? "Restored \(restoredEntries.count) entries"
            : "Restored \(restoredEntries.first?.dateString ?? "entry")"
        return true
    }

    @discardableResult
    func restoreMountedEntryFromTrash(
        _ target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard isCurrentMountedLifecycleTarget(target) else {
            statusMessage = "This entry changed while the menu was open."
            return false
        }
        if let localDraft = firstInstallDrafts.first(where: {
            $0.isTrashed && $0.entryID.description == target.storageID
        }) {
            await restoreFirstInstallDraftFromTrash(localDraft)
            return firstInstallDrafts.contains {
                !$0.isTrashed && $0.entryID.description == target.storageID
            }
        }
        guard let base = versionedState.entry(storageID: target.storageID),
              base.entry.sidecar.isTrashed else { return false }
        let resolution = await performRepositoryMutation("Restoring entry") { service in
            await service.lifecycle(base: base, action: .restoreFromTrash)
        }
        guard case .committed(let changes) = resolution,
              let restored = changes.upserts.first?.entry else { return false }
        selectedEntry = restored
        replaceEntrySelection(with: restored)
        dayMedia = restored.sidecar.mediaRefs
        selectedDate = restored.date
        isShowingTrash = false
        statusMessage = "Restored \(restored.dateString)"
        return true
    }

    /// A row context menu names one concrete Trash row. It must never inherit
    /// a previously established list multi-selection; batch restore belongs
    /// exclusively to the explicit selection toolbar.
    @discardableResult
    func restoreTrashEntryExactly(_ entry: JournalEntry) async -> Bool {
        await restoreMountedEntryFromTrash(lifecycleTarget(for: entry))
    }

    func restoreEntryFromTrash(date: Date) async {
        let targetDate = Calendar.current.startOfDay(for: date)
        if Calendar.current.isDate(targetDate, inSameDayAs: selectedDate), isShowingTrash {
            await restoreSelectedEntryFromTrash()
            return
        }

        guard let base = versionedState.trash.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        }) else { return }
        await restoreEntryFromTrash(base)
    }

    func restoreEntryFromTrash(_ entry: JournalEntry) async {
        if let localDraft = firstInstallDrafts.first(where: {
            $0.isTrashed && $0.entryID.description == entry.id
        }) {
            await restoreFirstInstallDraftFromTrash(localDraft)
            return
        }
        if entry.id == selectedEntry.id, isShowingTrash {
            await restoreSelectedEntryFromTrash()
            return
        }

        guard let base = versionedState.entry(storageID: entry.id) else { return }
        await restoreEntryFromTrash(base)
    }

    private func restoreEntryFromTrash(_ base: VersionedEntry) async {
        let resolution = await performRepositoryMutation("Restoring entry") { service in
            await service.lifecycle(base: base, action: .restoreFromTrash)
        }
        if case .committed(let changes) = resolution,
           let restored = changes.upserts.first?.entry {
            statusMessage = "Restored \(restored.dateString)"
        }
    }

    func permanentlyDeleteSelectedEntry() async {
        _ = await permanentlyDeleteMountedEntries(
            capturedSelectedTrashLifecycleTargets()
        )
    }

    @discardableResult
    func permanentlyDeleteMountedEntries(
        _ targets: [MountedEntryLifecycleTarget]
    ) async -> Bool {
        guard canLeaveCurrentEditorDraft() else { return false }
        guard canMutateCapturedTrashEntries(targets) else {
            statusMessage = "The selected Trash entries changed while the menu was open."
            return false
        }
        let targetEntryIDs = targets.map(\.storageID)
        if targets.count == 1,
           let targetID = targetEntryIDs.first,
           let localDraft = firstInstallDrafts.first(where: {
               $0.isTrashed && $0.entryID.description == targetID
           }) {
            guard await permanentlyDeleteFirstInstallDraft(localDraft) else { return false }
            if let nextTrash = filteredTrashEntries.first {
                await selectTrashEntry(entry: nextTrash)
            } else if let latest = filteredEntries.first {
                await select(entry: latest, refreshMedia: false)
            } else {
                selectedFirstInstallDraftID = nil
                selectedEntry = JournalEntry(date: clock.now())
                clearEntrySelection()
                selectedDate = selectedEntry.date
                dayMedia = []
                isShowingTrash = false
            }
            statusMessage = "Deleted \(DateFormatting.dayString(from: localDraft.date))"
            return true
        }
        let deletedEntries = filteredTrashEntries.filter { targetEntryIDs.contains($0.id) }
        let deletedLabel = deletedEntries.count > 1
            ? "\(deletedEntries.count) entries"
            : (deletedEntries.first?.dateString ?? DateFormatting.dayString(from: selectedDate))
        let bases = targetEntryIDs.compactMap { versionedState.entry(storageID: $0) }
        guard bases.count == targetEntryIDs.count else { return false }
        let resolution = await performRepositoryMutation("Deleting entries permanently") { service in
            await service.batchLifecycle(bases: bases, action: .deletePermanently)
        }
        guard case .committed = resolution else { return false }
        if let nextTrash = trashEntries.first {
            await selectTrashEntry(entry: nextTrash)
        } else if let latest = entries.first {
            await select(entry: latest)
        } else {
            selectedEntry = JournalEntry(date: clock.now())
            clearEntrySelection()
            selectedDate = selectedEntry.date
            dayMedia = []
            isShowingTrash = false
        }
        statusMessage = "Deleted \(deletedLabel)"
        return true
    }

    @discardableResult
    func permanentlyDeleteMountedEntry(
        _ target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard isCurrentMountedLifecycleTarget(target) else {
            statusMessage = "This entry changed while the menu was open."
            return false
        }
        guard canLeaveCurrentEditorDraft() else { return false }
        if let localDraft = firstInstallDrafts.first(where: {
            $0.isTrashed && $0.entryID.description == target.storageID
        }) {
            guard await permanentlyDeleteFirstInstallDraft(localDraft) else {
                return false
            }
            await selectAfterMountedTrashRemoval(target.storageID)
            statusMessage = "Deleted \(DateFormatting.dayString(from: localDraft.date))"
            return true
        }
        guard let base = versionedState.entry(storageID: target.storageID),
              base.entry.sidecar.isTrashed else { return false }
        let resolution = await performRepositoryMutation("Deleting entry permanently") { service in
            await service.lifecycle(base: base, action: .deletePermanently)
        }
        guard case .committed = resolution else { return false }
        await selectAfterMountedTrashRemoval(target.storageID)
        statusMessage = "Deleted \(base.entry.dateString)"
        return true
    }

    /// A singular confirmation dialog is an exact-entry operation even when
    /// the row also participates in a Mac or iPhone list multi-selection.
    @discardableResult
    func permanentlyDeleteTrashEntryExactly(_ entry: JournalEntry) async -> Bool {
        await permanentlyDeleteMountedEntry(lifecycleTarget(for: entry))
    }

    private func lifecycleTarget(for entry: JournalEntry) -> MountedEntryLifecycleTarget {
        let logicalID = entry.sidecar.logicalEntryID
            ?? (try? EntryID.legacyCompatible(storageBasename: entry.id))
            ?? firstInstallDrafts.first(where: {
                $0.entryID.description == entry.id
            })?.entryID
        return MountedEntryLifecycleTarget(
            logicalID: logicalID,
            storageID: entry.id,
            rootID: currentJournalRootID,
            rootSessionGeneration: journalRootSessionGeneration
        )
    }

    private func isCurrentMountedLifecycleTarget(
        _ target: MountedEntryLifecycleTarget
    ) -> Bool {
        guard target.rootID == currentJournalRootID,
              target.rootSessionGeneration == journalRootSessionGeneration else {
            return false
        }
        guard let logicalID = target.logicalID else { return false }
        if let currentLogicalID = versionedState.logicalID(storageID: target.storageID) {
            return logicalID == currentLogicalID
        }
        if target.storageID == logicalID.description,
           versionedState.entry(logicalID: logicalID) != nil {
            // The temporary storage ID is the logical UUID while a protected
            // first-install draft is local. Promotion may replace that row
            // with its canonical date-prefixed basename without changing the
            // mounted entry identity or journal session.
            return true
        }
        return firstInstallDrafts.contains {
            $0.entryID == logicalID
                && $0.entryID.description == target.storageID
        }
    }

    private func selectAfterMountedTrashRemoval(_ removedStorageID: String) async {
        guard selectedEntry.id == removedStorageID else { return }
        if let nextTrash = trashEntries.first(where: { $0.id != removedStorageID }) {
            await selectTrashEntry(entry: nextTrash)
        } else if let latest = entries.first {
            await select(entry: latest)
        } else {
            selectedFirstInstallDraftID = nil
            selectedEntry = JournalEntry(date: clock.now())
            clearEntrySelection()
            selectedDate = selectedEntry.date
            dayMedia = []
            isShowingTrash = false
        }
    }

    func permanentlyDeleteEntry(date: Date) async {
        let targetDate = Calendar.current.startOfDay(for: date)
        if Calendar.current.isDate(targetDate, inSameDayAs: selectedDate) {
            await permanentlyDeleteSelectedEntry()
            return
        }

        let deletedDay = DateFormatting.dayString(from: targetDate)
        guard let base = versionedState.trash.first(where: {
            Calendar.current.isDate($0.entry.date, inSameDayAs: targetDate)
        }) else { return }
        let resolution = await performRepositoryMutation("Deleting entry permanently") { service in
            await service.lifecycle(base: base, action: .deletePermanently)
        }
        if case .committed = resolution {
            statusMessage = "Deleted \(deletedDay)"
        }
    }

    func permanentlyDeleteEntry(_ entry: JournalEntry) async {
        if let localDraft = firstInstallDrafts.first(where: {
            $0.isTrashed && $0.entryID.description == entry.id
        }) {
            guard await permanentlyDeleteFirstInstallDraft(localDraft) else { return }
            if selectedEntry.id == entry.id {
                if let nextTrash = filteredTrashEntries.first {
                    await selectTrashEntry(entry: nextTrash)
                } else {
                    selectedFirstInstallDraftID = nil
                    selectedEntry = JournalEntry(date: clock.now())
                    clearEntrySelection()
                    selectedDate = selectedEntry.date
                    dayMedia = []
                    isShowingTrash = false
                }
            }
            statusMessage = "Deleted \(DateFormatting.dayString(from: localDraft.date))"
            return
        }
        if entry.id == selectedEntry.id {
            await permanentlyDeleteSelectedEntry()
            return
        }

        let deletedDay = entry.dateString
        guard let base = versionedState.entry(storageID: entry.id) else { return }
        let resolution = await performRepositoryMutation("Deleting entry permanently") { service in
            await service.lifecycle(base: base, action: .deletePermanently)
        }
        if case .committed = resolution {
            statusMessage = "Deleted \(deletedDay)"
        }
    }

    func addMediaToEntry(_ ref: MediaRef) {
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Adding media to entry",
                    mutations: [.add(refs: [ref])]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(target, label: "Adding media to entry", mutations: [.add(refs: [ref])])
        }
    }

    func addMediaToEntryAndWait(_ ref: MediaRef) async -> Bool {
        await mutateSelectedEntryMediaAndWait(
            label: "Adding media to entry",
            mutation: .add(refs: [ref])
        )
    }

    func addMediaToEntryAndWait(_ refs: [MediaRef]) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateSelectedEntryMediaAndWait(
            label: "Adding \(refs.count) media to entry",
            mutation: .add(refs: refs)
        )
    }

    func addMediaToEntry(_ refs: [MediaRef]) {
        guard !refs.isEmpty else { return }
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Adding \(refs.count) media to entry",
                    mutations: [.add(refs: refs)]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(
                target,
                label: "Adding \(refs.count) media to entry",
                mutations: [.add(refs: refs)]
            )
        }
    }

    /// The editor's remove (✕). The photo disappears at once; the shared
    /// revision is written in the background (one batch for quick taps) and
    /// restored with a notice if it cannot be written. While writing is still
    /// starting, the removal waits and runs when writing is ready.
    func requestMediaRemoval(_ ref: MediaRef) {
        if isEditingFirstInstallDraft {
            removeMediaFromEntry(ref)
            return
        }
        if canMutateJournal, !canMutateSelectedEntryMedia {
            // Writing is ready but unsaved text blocks media changes.
            postUserNotice(disabledMetadataActionsNote ?? "This photo can't be removed right now.")
            return
        }
        let entryID = selectedEntry.id
        var queued = queuedMediaRemovals[entryID] ?? []
        if !queued.contains(where: { $0.representsSameMedia(as: ref) }) {
            queued.append(ref)
        }
        queuedMediaRemovals[entryID] = queued
        if canMutateJournal {
            Task { await applyQueuedMediaRemovals() }
        } else {
            retryWritingSetupFromUserAction()
            postUserNotice("Removing once iCloud is ready.")
        }
    }

    /// Writes queued removals once writing is available; one batch per entry
    /// at a time. A removal that cannot be written while writing is ready is
    /// dropped (the photo returns) with a notice; otherwise it stays queued.
    func applyQueuedMediaRemovals() async {
        guard !isApplyingQueuedMediaRemovals else { return }
        isApplyingQueuedMediaRemovals = true
        defer { isApplyingQueuedMediaRemovals = false }
        while canMutateJournal, !hasUnsavedEditorDraft,
              let (entryID, refs) = queuedMediaRemovals.first(where: { !$0.value.isEmpty }) {
            guard let target = entryMutationTarget(storageID: entryID) else {
                queuedMediaRemovals[entryID] = nil
                writerTrace(
                    "media: remove failed result=noTarget hasLogicalID=\(versionedState.logicalID(storageID: entryID) != nil) hasRepositorySession=\(repositorySession != nil)"
                )
                postUserNotice(
                    "Couldn't remove the photo: this entry is no longer in the journal."
                )
                continue
            }
            let removed = await mutateEntry(
                target,
                label: "Removing media from entry",
                mutations: [.remove(refs: refs)]
            )
            let remaining = (queuedMediaRemovals[entryID] ?? []).filter { queued in
                !refs.contains { $0.representsSameMedia(as: queued) }
            }
            queuedMediaRemovals[entryID] = remaining.isEmpty ? nil : remaining
            if !removed, canMutateJournal {
                let reason = lastMediaMutationFailureReason
                    ?? "the change could not be saved."
                postUserNotice("Couldn't remove the photo: \(Self.lowercasingFirst(reason))")
            } else if !removed {
                // Writing went away mid-way: keep waiting for it.
                var kept = queuedMediaRemovals[entryID] ?? []
                kept.append(contentsOf: refs)
                queuedMediaRemovals[entryID] = kept
                break
            }
        }
    }

    func removeMediaFromEntry(_ ref: MediaRef) {
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Removing media from entry",
                    mutations: [.remove(refs: [ref])]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(target, label: "Removing media from entry", mutations: [.remove(refs: [ref])])
        }
    }

    func removeMediaFromEntryAndWait(_ ref: MediaRef) async -> Bool {
        await mutateSelectedEntryMediaAndWait(
            label: "Removing media from entry",
            mutation: .remove(refs: [ref])
        )
    }

    func removeMediaFromEntryAndWait(_ refs: [MediaRef]) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateSelectedEntryMediaAndWait(
            label: "Removing \(refs.count) media from entry",
            mutation: .remove(refs: refs)
        )
    }

    func removeMediaFromEntry(_ refs: [MediaRef]) {
        guard !refs.isEmpty else { return }
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Removing \(refs.count) media from entry",
                    mutations: [.remove(refs: refs)]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(
                target,
                label: "Removing \(refs.count) media from entry",
                mutations: [.remove(refs: refs)]
            )
        }
    }

    func restoreMediaToEntry(_ ref: MediaRef) {
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Restoring media to entry",
                    mutations: [.restore(refs: [ref])]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(target, label: "Restoring media to entry", mutations: [.restore(refs: [ref])])
        }
    }

    func restoreMediaToEntryAndWait(_ ref: MediaRef) async -> Bool {
        await mutateSelectedEntryMediaAndWait(
            label: "Restoring media to entry",
            mutation: .restore(refs: [ref])
        )
    }

    func restoreMediaToEntryAndWait(_ refs: [MediaRef]) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateSelectedEntryMediaAndWait(
            label: "Restoring \(refs.count) media to entry",
            mutation: .restore(refs: refs)
        )
    }

    func addMediaToEntryAndWait(
        _ ref: MediaRef,
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        await mutateMountedEntryMediaAndWait(
            target,
            label: "Adding media to entry",
            mutation: .add(refs: [ref])
        )
    }

    func addMediaToEntryAndWait(
        _ refs: [MediaRef],
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateMountedEntryMediaAndWait(
            target,
            label: "Adding \(refs.count) media to entry",
            mutation: .add(refs: refs)
        )
    }

    func removeMediaFromEntryAndWait(
        _ ref: MediaRef,
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        await mutateMountedEntryMediaAndWait(
            target,
            label: "Removing media from entry",
            mutation: .remove(refs: [ref])
        )
    }

    func removeMediaFromEntryAndWait(
        _ refs: [MediaRef],
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateMountedEntryMediaAndWait(
            target,
            label: "Removing \(refs.count) media from entry",
            mutation: .remove(refs: refs)
        )
    }

    func restoreMediaToEntryAndWait(
        _ ref: MediaRef,
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        await mutateMountedEntryMediaAndWait(
            target,
            label: "Restoring media to entry",
            mutation: .restore(refs: [ref])
        )
    }

    func restoreMediaToEntryAndWait(
        _ refs: [MediaRef],
        target: MountedEntryLifecycleTarget
    ) async -> Bool {
        guard !refs.isEmpty else { return false }
        return await mutateMountedEntryMediaAndWait(
            target,
            label: "Restoring \(refs.count) media to entry",
            mutation: .restore(refs: refs)
        )
    }

    func mountedEntry(
        for target: MountedEntryLifecycleTarget
    ) -> JournalEntry? {
        guard isCurrentMountedLifecycleTarget(target),
              let logicalID = target.logicalID else { return nil }
        if let localDraft = firstInstallDrafts.first(where: {
            $0.entryID == logicalID
                && $0.entryID.description == target.storageID
        }) {
            return firstInstallDraftEntry(localDraft)
        }
        if target.storageID == logicalID.description,
           let promoted = versionedState.entry(logicalID: logicalID) {
            // A first-install draft uses its logical ID as its temporary
            // storage ID. Promotion may finish while a preview is open; keep
            // the exact logical target mounted without allowing an arbitrary
            // storage rename to bypass the preview's root/session fence.
            return promoted.entry
        }
        guard let base = versionedState.entry(storageID: target.storageID),
              base.id == logicalID else { return nil }
        return base.entry
    }

    /// Confirms that a selection attempt resolved the exact mounted row that
    /// initiated it. A Timeline outline/placeholder, stale row, wrong Trash
    /// lifecycle, or failed selection must never reveal the prior editor.
    func isExactSelectedEntryReadyToOpen(
        _ entry: JournalEntry,
        expectsTrashed: Bool
    ) -> Bool {
        guard selectedEntry.id == entry.id,
              !isSelectedTimelineCatalogPlaceholder else { return false }
        let target = mountedLifecycleTarget(for: entry)
        guard let current = mountedEntry(for: target),
              current.id == selectedEntry.id else { return false }
        return current.sidecar.isTrashed == expectsTrashed
    }

    func canMutateMountedEntryMedia(
        _ target: MountedEntryLifecycleTarget
    ) -> Bool {
        guard let entry = mountedEntry(for: target),
              !entry.sidecar.isTrashed else { return false }
        if firstInstallDrafts.contains(where: {
            $0.entryID == target.logicalID
                && $0.entryID.description == target.storageID
                && !$0.isTrashed
        }) {
            return true
        }
        return canMutateJournal && !hasUnsavedEditorDraft
    }

    func restoreMediaToEntry(_ refs: [MediaRef]) {
        guard !refs.isEmpty else { return }
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            Task {
                await mutateFirstInstallDraftMedia(
                    entryID: entryID,
                    label: "Restoring \(refs.count) media to entry",
                    mutations: [.restore(refs: refs)]
                )
            }
            return
        }
        guard let target = selectedEntryMutationTarget() else { return }
        Task {
            await mutateEntry(
                target,
                label: "Restoring \(refs.count) media to entry",
                mutations: [.restore(refs: refs)]
            )
        }
    }

    private func mutateSelectedEntryMediaAndWait(
        label: String,
        mutation: MediaMutation
    ) async -> Bool {
        if isEditingFirstInstallDraft,
           let entryID = selectedFirstInstallDraftID {
            return await mutateFirstInstallDraftMedia(
                entryID: entryID,
                label: label,
                mutations: [mutation]
            )
        }
        guard let target = selectedEntryMutationTarget() else { return false }
        return await mutateEntry(target, label: label, mutations: [mutation])
    }

    private func mutateMountedEntryMediaAndWait(
        _ mountedTarget: MountedEntryLifecycleTarget,
        label: String,
        mutation: MediaMutation
    ) async -> Bool {
        guard canMutateMountedEntryMedia(mountedTarget),
              let logicalID = mountedTarget.logicalID else {
            statusMessage = "The entry changed while the media preview was open."
            return false
        }
        if firstInstallDrafts.contains(where: {
            $0.entryID == logicalID
                && $0.entryID.description == mountedTarget.storageID
                && !$0.isTrashed
        }) {
            let committedLocally = await mutateFirstInstallDraftMedia(
                entryID: logicalID,
                label: label,
                mutations: [mutation]
            )
            if committedLocally { return true }

            // Promotion deletes the local record only after the same logical
            // entry has reached the canonical repository. If that handoff won
            // the race with this update, retry the idempotent media mutation
            // against that exact logical entry in the still-mounted session.
            guard !firstInstallDrafts.contains(where: {
                $0.entryID == logicalID
            }),
                  let promotedTarget = entryMutationTarget(
                      logicalID: logicalID
                  ) else { return false }
            return await mutateEntry(
                promotedTarget,
                label: label,
                mutations: [mutation]
            )
        }
        let resolvedTarget = entryMutationTarget(
            storageID: mountedTarget.storageID
        ) ?? (mountedTarget.storageID == logicalID.description
            ? entryMutationTarget(logicalID: logicalID)
            : nil)
        guard let target = resolvedTarget,
              target.logicalID == logicalID else {
            statusMessage = "The entry changed while the media preview was open."
            return false
        }
        return await mutateEntry(target, label: label, mutations: [mutation])
    }

    @discardableResult
    private func mutateFirstInstallDraftMedia(
        entryID: EntryID,
        label: String,
        mutations: [MediaMutation]
    ) async -> Bool {
        guard let record = firstInstallDrafts.first(where: {
            $0.entryID == entryID
        }) else { return false }
        let store = firstInstallDraftStore
        let updatedAt = clock.now()
        let saved = await Task.detached(priority: .utility) {
            try? store.updateMedia(
                entryID: record.entryID,
                date: record.date,
                mutations: mutations,
                preservingCanonicalCommit: record.canonicalCommit,
                updatedAt: updatedAt
            )
        }.value
        guard let saved else {
            statusMessage = "This media change could not be saved on this iPhone."
            return false
        }
        if let index = firstInstallDrafts.firstIndex(where: {
            $0.entryID == saved.entryID
        }), firstInstallDrafts[index].generation <= saved.generation {
            firstInstallDrafts[index] = saved
            firstInstallDrafts.sort { $0.updatedAt > $1.updatedAt }
        }
        scheduleFirstInstallDraftPromotionIfNeeded()
        if selectedFirstInstallDraftID == entryID {
            selectedEntry = firstInstallDraftEntry(saved)
            dayMedia = saved.mediaRefs
            statusMessage = label
        }
        return true
    }

    private func entryMutationTarget(storageID: String) -> EntryMutationTarget? {
        guard let logicalID = versionedState.logicalID(storageID: storageID),
              let target = entryMutationTarget(logicalID: logicalID),
              target.base.locator.storageBasename == storageID
        else { return nil }
        return target
    }

    private func entryMutationTarget(
        logicalID: EntryID
    ) -> EntryMutationTarget? {
        guard let base = versionedState.entry(logicalID: logicalID),
              let rootSession = rootCoordinator.snapshot().currentSession,
              let repositorySessionID = repositorySession?.id
        else { return nil }
        return EntryMutationTarget(
            logicalID: logicalID,
            base: base,
            dateString: base.entry.dateString,
            rootSession: rootSession,
            repositorySessionID: repositorySessionID
        )
    }

    private func selectedEntryMutationTarget() -> EntryMutationTarget? {
        guard let target = entryMutationTarget(storageID: selectedEntry.id) else {
            statusMessage = "Save this entry before changing its media."
            return nil
        }
        return target
    }

    @discardableResult
    private func mutateEntry(
        _ target: EntryMutationTarget,
        label: String,
        mutations: [MediaMutation]
    ) async -> Bool {
        lastMediaMutationFailureReason = nil
        var resolutionKind = "none"
        var conflictRetries = 0
        func fail(_ reason: String) -> Bool {
            statusMessage = reason
            lastMediaMutationFailureReason = reason
            // Content-free: no entry IDs, titles, or media keys. Published in
            // the iCloud diagnostics file so a failure on a phone can be read
            // back without asking the user to reproduce it.
            writerTrace(
                "media: \(label) failed result=\(resolutionKind) conflictRetries=\(conflictRetries) canMutate=\(canMutateJournal) reason=\(reason)"
            )
            return false
        }
        await applyUITestSelectedEntryMutationDelayIfNeeded()
        guard !Task.isCancelled else { return fail("The media change was cancelled.") }
        guard !hasUnsavedEditorDraft else {
            return fail("Save the current text draft before changing media.")
        }
        var base = target.base
        for mutation in mutations {
            guard !hasUnsavedEditorDraft else {
                return fail("Save the current text draft before changing media.")
            }
            // Background media indexing and iCloud hydration write new
            // revisions of the same entry while it is open, so the revision
            // captured at tap time is often stale. A media mutation is a
            // semantic edit (hide/pin these refs), so it is replayed onto the
            // newer revision instead of failing on the revision conflict.
            var resolution: JournalRepositoryMutationResolution?
            var attempt = 0
            while true {
                attempt += 1
                let operationBase = base
                resolution = await performRepositoryMutation(
                    label,
                    expectedRootSession: target.rootSession,
                    expectedRepositorySessionID: target.repositorySessionID,
                    requiresCleanEditorDraft: true
                ) { service in
                    await service.applyMedia(base: operationBase, mutation: mutation)
                }
                guard case .conflict(let current) = resolution,
                      current.id == target.logicalID,
                      !mediaMutation(mutation, isReflectedIn: current.entry),
                      attempt < Self.mediaMutationConflictRetryLimit,
                      !Task.isCancelled
                else { break }
                conflictRetries += 1
                writerTrace("media: \(label) rebasing after revision conflict (\(conflictRetries))")
                base = current
            }
            resolutionKind = Self.mediaResolutionKind(resolution)
            let updated: VersionedEntry?
            switch resolution {
            case .committed(let changes):
                updated = changes.upserts.first(where: {
                    $0.id == target.logicalID
                }) ?? versionedState.entry(logicalID: target.logicalID)
            case .pending(let operation):
                updated = await waitForPendingMediaMutation(
                    operationID: operation.operationID,
                    target: target,
                    mutation: mutation,
                    label: label
                )
            case .requiresSnapshot:
                updated = versionedState.entry(logicalID: target.logicalID)
                    .flatMap { current in
                        mediaMutation(mutation, isReflectedIn: current.entry)
                            ? current
                            : nil
                    }
                if updated == nil {
                    statusMessage =
                        "The journal reloaded, but this media change was not confirmed."
                }
            case .conflict(let current):
                // The newer revision may already carry this change (another
                // device or an earlier tap wrote it): that is success.
                if current.id == target.logicalID,
                   mediaMutation(mutation, isReflectedIn: current.entry) {
                    updated = current
                } else {
                    updated = nil
                    lastMediaMutationFailureReason = current.id == target.logicalID
                        ? "The entry kept changing while saving. Try again in a moment."
                        : "The entry is no longer available."
                }
            case .rejected(let rejection):
                updated = nil
                lastMediaMutationFailureReason = Self.mediaMutationRejectionReason(rejection)
            case .failed(let failure):
                updated = nil
                lastMediaMutationFailureReason = failure.errorDescription
            case nil:
                // The admission path already explained why in statusMessage.
                updated = nil
                lastMediaMutationFailureReason = statusMessage
            }
            guard let updated else {
                if Task.isCancelled {
                    return fail("The media change was cancelled.")
                }
                return fail(
                    lastMediaMutationFailureReason
                        ?? "The change could not be saved."
                )
            }
            guard updated.id == target.logicalID else {
                return fail("The entry is no longer available.")
            }
            guard mediaMutation(mutation, isReflectedIn: updated.entry) else {
                return fail("The media change completed without updating this entry.")
            }
            base = updated
        }
        statusMessage = "Updated \(target.dateString)"
        return true
    }

    private static let mediaMutationConflictRetryLimit = 4

    private static func mediaResolutionKind(
        _ resolution: JournalRepositoryMutationResolution?
    ) -> String {
        switch resolution {
        case .committed: return "committed"
        case .conflict: return "conflict"
        case .pending: return "pending"
        case .requiresSnapshot: return "requiresSnapshot"
        case .rejected(let rejection): return "rejected.\(rejection.code.rawValue)"
        case .failed: return "failed"
        case nil: return "notAdmitted"
        }
    }

    static func mediaMutationRejectionReason(_ rejection: RepositoryRejection) -> String {
        switch rejection.code {
        case .entryNotFound:
            return "This entry is no longer in the journal."
        case .permissionDenied:
            return "Daypost doesn't have permission to write to the journal folder."
        case .temporarilyUnavailable:
            return "iCloud Drive isn't ready to save yet. Try again in a moment."
        case .rootIdentityChanged, .writerCapabilityChanged:
            return "The journal folder changed. Reopen the entry and try again."
        case .recoveryRequired, .canonicalDivergence, .branchConflict:
            return "This entry has unresolved edits from another device. Resolve them first."
        case .cancelled:
            return "The media change was cancelled."
        case .invalidCommand, .operationIDPayloadMismatch, .unsupportedSchema:
            return "This entry was saved by a newer or incompatible version of Daypost."
        }
    }

    static func lowercasingFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        // Keep proper nouns such as "Daypost" and "iCloud" as written.
        if text.hasPrefix("Daypost") || text.hasPrefix("iCloud") { return text }
        return first.lowercased() + text.dropFirst()
    }

    private func waitForPendingMediaMutation(
        operationID: UUID,
        target: EntryMutationTarget,
        mutation: MediaMutation,
        label: String
    ) async -> VersionedEntry? {
        while !Task.isCancelled {
            guard rootCoordinator.isCurrent(target.rootSession),
                  repositorySession?.id == target.repositorySessionID else {
                statusMessage =
                    "The journal changed before the media update was confirmed."
                return nil
            }

            switch journalMutationStatesByID[operationID] {
            case .succeeded:
                guard let current = versionedState.entry(
                    logicalID: target.logicalID
                ), mediaMutation(mutation, isReflectedIn: current.entry) else {
                    statusMessage =
                        "The media update completed, but a newer entry revision replaced it."
                    return nil
                }
                return current
            case .recoveryRequired(_, _, let message),
                 .failed(_, _, let message):
                statusMessage = message
                return nil
            case .running, .pending, nil:
                try? await scheduler.sleep(nanoseconds: 100_000_000)
            }
        }
        return nil
    }

    private func mediaMutation(
        _ mutation: MediaMutation,
        isReflectedIn entry: JournalEntry
    ) -> Bool {
        func contains(_ ref: MediaRef, in refs: [MediaRef]) -> Bool {
            refs.contains {
                $0.stableKey == ref.stableKey
                    || $0.representsSameMedia(as: ref)
            }
        }

        switch mutation {
        case .add(let refs):
            return refs.allSatisfy {
                contains($0, in: entry.sidecar.pinnedMedia)
                    && !contains($0, in: entry.sidecar.hiddenMedia)
            }
        case .refreshMetadata(let refs):
            return refs.allSatisfy {
                contains($0, in: entry.sidecar.mediaRefs)
            }
        case .remove(let refs):
            return refs.allSatisfy {
                contains($0, in: entry.sidecar.hiddenMedia)
                    && !contains($0, in: entry.sidecar.pinnedMedia)
            }
        case .restore(let refs):
            return refs.allSatisfy {
                contains($0, in: entry.sidecar.mediaRefs)
                    && !contains($0, in: entry.sidecar.hiddenMedia)
            }
        case .setPinned(let ref, let isPinned):
            return contains(ref, in: entry.sidecar.pinnedMedia) == isPinned
                && (!isPinned || !contains(ref, in: entry.sidecar.hiddenMedia))
        case .setHidden(let ref, let isHidden):
            return contains(ref, in: entry.sidecar.hiddenMedia) == isHidden
                && (!isHidden || !contains(ref, in: entry.sidecar.pinnedMedia))
        case .updateAvailability(let ref, let result):
            return (entry.sidecar.mediaRefs
                + entry.sidecar.pinnedMedia
                + entry.sidecar.hiddenMedia)
                .first(where: {
                    $0.stableKey == ref.stableKey
                        || $0.representsSameMedia(as: ref)
                })?
                .availabilityByDevice[DeviceIdentity.currentID] == result
        }
    }

    private func applyUITestSelectedEntryMutationDelayIfNeeded() async {
        let nanoseconds = Self.uiTestSelectedEntryMutationDelayNanoseconds
        guard nanoseconds > 0,
              Self.isIsolatedUITestJournalRoot(store.rootURL)
        else { return }
        try? await scheduler.sleep(nanoseconds: nanoseconds)
    }

    private func applyUITestMetadataAdmissionDelayIfNeeded() async {
        guard Self.isIsolatedUITestJournalRoot(store.rootURL) else { return }
        if shouldExposeUITestMetadataAdmissionBarrierControl {
            guard !didEnterUITestMetadataAdmissionBarrier else { return }
            didEnterUITestMetadataAdmissionBarrier = true
            isUITestMetadataAdmissionBarrierWaiting = true
            await uiTestMetadataAdmissionBarrier.wait()
            isUITestMetadataAdmissionBarrierWaiting = false
            return
        }
        #if UI_TEST_SUPPORT
        guard let raw = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_METADATA_ADMISSION_DELAY_MS"
        ], let milliseconds = UInt64(raw) else { return }
        try? await scheduler.sleep(
            nanoseconds: min(milliseconds, 5_000) * 1_000_000
        )
        #else
        return
        #endif
    }

    nonisolated private static var uiTestSelectedEntryMutationDelayNanoseconds: UInt64 {
        #if UI_TEST_SUPPORT
        guard let raw = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_SELECTED_MUTATION_DELAY_MS"
        ], let milliseconds = UInt64(raw) else { return 0 }
        return min(milliseconds, 5_000) * 1_000_000
        #else
        return 0
        #endif
    }

    @discardableResult
    private func transitionJournalRoot(
        to url: URL,
        bookmarkData: Data?,
        refreshBookmarkAfterSnapshot: Bool = false,
        defaultsIntent: JournalRootDefaultsIntent,
        allowsMissingManagedRoot: Bool,
        successStatus: String
    ) async -> Bool {
        guard !hasUnsavedEditorDraft || isEditingFirstInstallDraft else {
            statusMessage = "Save or resolve the current draft before switching journals."
            return false
        }
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(
            .rootTransitionStarted
        )
        if rootTransitionPresentationGeneration < UInt64.max {
            rootTransitionPresentationGeneration += 1
        }
        let presentationGeneration = rootTransitionPresentationGeneration
        let previousLoadingState = isLoadingEntries
        let standardizedURL = url.standardizedFileURL
        let deviceName = Self.appDeviceName
        let errorBox = JournalRootLoadErrorBox()
        #if os(macOS)
        let entryTreeStampsBox = JournalEntryTreeStampsBox()
        #endif
        let installIdentity = appInstallIdentity
        let installIdentityError = appInstallIdentityError
        let writerBuild = Self.currentAppBuild
        let scheduler = scheduler
        let automaticBackupURL = try? Self.prepareAutomaticBackupRootURL()
        let candidateCoordinatorID = JournalRootID(
            identityMaterial: "candidate:\(UUID().uuidString)"
        )
        let previousRootSession = rootCoordinator.snapshot().currentSession
        let previousRepositorySessionID = repositorySession?.id
        guard let gateTransition = mutationAdmissionGate.closeAdmission(
            for: previousRepositorySessionID
        ) else {
            statusMessage = "Another journal folder transition is already finishing."
            return false
        }
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        cancelProductionWritingPreparation()
        cancelFirstInstallDraftPromotion()
        cancelTimelineMediaIndexing()
        cancelPendingRepositoryReconciliations()
        let drainOutcome = await mutationAdmissionGate.waitUntilDrained(
            for: gateTransition,
            timeout: .seconds(8)
        )
        let effectiveDrainOutcome: JournalSessionMutationGate.DrainWaitOutcome =
            Task.isCancelled ? .cancelled : drainOutcome
        guard effectiveDrainOutcome == .drained else {
            _ = mutationAdmissionGate.cancelTransition(gateTransition)
            recordRootDrainFailure(
                label: "Opening journal folder",
                outcome: effectiveDrainOutcome
            )
            publishDeferredPendingRepositoryOperationsIfReopened(
                expectedRootSession: previousRootSession,
                expectedRepositorySession: previousRepositorySessionID
            )
            isLoadingEntries = previousLoadingState
            return false
        }
        guard mutationAdmissionGate.claimAfterDrain(gateTransition) else {
            return false
        }
        isLoadingEntries = true
        statusMessage = "Opening journal folder..."

        var appliedRoot: PreparedJournalRoot?
        var appliedRepositorySessionID: JournalRepositorySessionID?
        var authorizedRepositorySession: JournalRepositorySession?
        let creationDateCache = creationDateCache
        let outcome = await rootCoordinator.transition(
            to: candidateCoordinatorID,
            validate: {
                do {
                    let validated = try await Task.detached(priority: .userInitiated) {
                        try Self.validateReadableJournalRoot(
                            standardizedURL,
                            allowsMissingManagedRoot: allowsMissingManagedRoot
                        )
                        return ValidatedJournalRoot(
                            url: standardizedURL,
                            store: JournalStore(
                                rootURL: standardizedURL,
                                deviceName: deviceName
                            ),
                            defaultsIntent: defaultsIntent,
                            allowsMissingManagedRoot: allowsMissingManagedRoot,
                            requiresSecurityScope: bookmarkData != nil
                                && Self.customJournalRootsRequireSecurityScope,
                            bookmarkData: bookmarkData
                        )
                    }.value
                    return validated
                } catch {
                    errorBox.record(error)
                    throw error
                }
            },
            acquireLease: { validated in
                do {
                    let lease = try AppJournalRootLease(
                        url: validated.url,
                        requiresSecurityScope: validated.requiresSecurityScope
                    )
                    return lease
                } catch {
                    errorBox.record(error)
                    throw error
                }
            },
            loadSnapshot: { validated, _ in
                do {
                    if Self.isIsolatedUITestTimelineCloneRoot(validated.url),
                       let delay = Self.uiTestRootTransitionLoadDelayNanoseconds {
                        try await scheduler.sleep(nanoseconds: delay)
                    }
                    return try await Task.detached(priority: .userInitiated) {
                        // Reuse the authoritative Core ownership-claim result
                        // instead of repeating a path comparison in the app.
                        // This is evaluated only after a missing managed root
                        // has been created, and repository construction below
                        // revalidates the exact root and marker again.
                        let isolatedUITestRootPrepared = try Self
                            .prepareCandidateJournalRootIfNeeded(validated)
                        #if os(macOS)
                        // Stamped before the snapshot is read: a change that
                        // lands during the read still differs from it.
                        entryTreeStampsBox.record(
                            JournalStore.entryTreeStamps(rootURL: validated.url)
                        )
                        #endif
                        #if UI_TEST_SUPPORT
                        let keepsProductionAccessReadOnly = ProcessInfo.processInfo
                            .environment[
                                "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY"
                            ] == "1"
                        #endif
                        let usesIsolatedUITestRepository = isolatedUITestRootPrepared
                        let repositoryRootID: JournalRootID
                        let repository: any JournalRepository
                        let writerAvailability: JournalRepositoryWriterAvailability
                        let productionController: JournalProductionAccessController?
                        let productionBackupProvider: JournalVerifiedProductionBackupProvider?
                        let productionAccess: JournalProductionAccessSnapshot?
                        if usesIsolatedUITestRepository, let installIdentity {
                            let composition = try JournalRepositoryComposition.production(
                                journalRootURL: validated.url
                            )
                            repositoryRootID = composition.supportLocation.rootID
                            _ = try await composition.recoverPendingTransactions()
                            let writerContext = JournalRepositoryWriterContext(
                                writerID: installIdentity.writerID,
                                currentBuild: writerBuild,
                                deviceIdentityDigest: installIdentity.deviceIdentityDigest,
                                rootIdentityDigest: repositoryRootID.opaqueValue
                            )
                            repository = try composition.makeIsolatedUITestRepository(
                                writerContext: writerContext
                            )
                            #if UI_TEST_SUPPORT
                            writerAvailability = keepsProductionAccessReadOnly
                                ? .writerActivationRequired
                                : .writable
                            #else
                            writerAvailability = .writable
                            #endif
                            productionController = nil
                            productionBackupProvider = nil
                            productionAccess = nil
                        } else if let installIdentity {
                            // This preliminary descriptor identity is only an
                            // input assertion. The controller opens and retains
                            // the sole production composition, then rejects any
                            // root replacement that occurred in between.
                            let assertedRootID = try JournalRootID.descriptorAnchored(
                                at: validated.url
                            )
                            let writerContext = JournalRepositoryWriterContext(
                                writerID: installIdentity.writerID,
                                currentBuild: writerBuild,
                                deviceIdentityDigest: installIdentity.deviceIdentityDigest,
                                rootIdentityDigest: assertedRootID.opaqueValue
                            )
                            let automaticBackupDestination: URL?
                            if let automaticBackupURL {
                                let destination = automaticBackupURL
                                    .appendingPathComponent(
                                        assertedRootID.opaqueValue,
                                        isDirectory: true
                                    )
                                try FileManager.default.createDirectory(
                                    at: destination,
                                    withIntermediateDirectories: true
                                )
                                automaticBackupDestination = destination
                            } else {
                                automaticBackupDestination = nil
                            }
                            let backupProvider = try JournalVerifiedProductionBackupProvider
                                .production(
                                    sourceRootURL: validated.url,
                                    destinationRootURL: automaticBackupDestination
                                )
                            let controller = try JournalProductionAccessController.production(
                                journalRootURL: validated.url,
                                writerContext: writerContext,
                                backupProvider: backupProvider
                            )
                            repositoryRootID = controller.rootID
                            repository = await controller.makeReadOnlyRepository()
                            // Exact registry/conflict/backup inspection can
                            // traverse the entire iCloud control plane. Keep the
                            // initial repository strictly read-only and let the
                            // model-owned preparation task resume durable intent
                            // after the first entry snapshot is on screen.
                            writerAvailability = .writerActivationRequired
                            productionController = controller
                            productionBackupProvider = backupProvider
                            productionAccess = nil
                        } else {
                            let composition = try JournalRepositoryComposition.production(
                                journalRootURL: validated.url
                            )
                            repositoryRootID = composition.supportLocation.rootID
                            _ = try await composition.recoverPendingTransactions()
                            repository = composition.makeReadOnlyRepository()
                            writerAvailability = .identityUnavailable(
                                (
                                    installIdentityError
                                        ?? JournalAppInstallIdentityError.ioFailure(code: EIO)
                                ).errorDescription ?? "Unknown identity error."
                            )
                            productionController = nil
                            productionBackupProvider = nil
                            productionAccess = nil
                        }
                        let state: VersionedJournalState
                        let authoritativeBranches: JournalEntryBranchSnapshot?
                        do {
                            // `snapshot()` already validates and loads the
                            // branch graph before reading canonical entries.
                            // Avoid a second complete branch traversal on the
                            // healthy launch path; the presentation snapshot is
                            // refreshed in the background after first paint.
                            if Self.shouldStreamICloudEntries(
                                from: validated.url
                            ) {
                                // A fresh iPhone must not wait for every
                                // ubiquitous item before mounting the normal
                                // timeline. The metadata-driven receiver applies
                                // each authenticated pair after this transition.
                                state = VersionedJournalState()
                            } else {
                                let snapshot = try await repository.snapshot()
                                state = VersionedJournalState(snapshot: snapshot)
                            }
                            authoritativeBranches = nil
                        } catch let error as JournalRepositoryError {
                            switch error {
                            case .branchConflict, .canonicalDivergence:
                                // Keep the shell available without guessing a
                                // projection, and load exact heads/divergences
                                // only on the exceptional diagnostic path.
                                state = VersionedJournalState()
                                authoritativeBranches = try? await repository
                                    .branchSnapshot()
                            default:
                                throw error
                            }
                        }
                        // Finder/iCloud conflict-copy diagnostics do not affect
                        // the canonical read projection. They are scanned in
                        // the background; production writes remain blocked by
                        // the controller until that scan is complete.
                        let conflictInboxSnapshot: JournalConflictInboxSnapshot? = nil
                        let draftRecoveryStore: JournalDraftRecoveryStore?
                        let draftRecoveryRecords: [JournalDraftRecoveryRecord]
                        let draftRecoveryHealth: DraftRecoveryHealth
                        do {
                            #if UI_TEST_SUPPORT
                            if usesIsolatedUITestRepository,
                               ProcessInfo.processInfo.environment[
                                "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_LOAD_FAILURE"
                               ] == "1" {
                                throw JournalDraftRecoveryError.corruptStorage
                            }
                            #endif
                            let preparedStore = try JournalDraftRecoveryStore(
                                rootID: repositoryRootID
                            )
                            let records = try preparedStore.loadAll()
                            draftRecoveryStore = preparedStore
                            draftRecoveryRecords = records
                            draftRecoveryHealth = .ready(recordCount: records.count)
                        } catch let error as JournalDraftRecoveryError {
                            draftRecoveryStore = nil
                            draftRecoveryRecords = []
                            let message = error.errorDescription
                                ?? "Local draft recovery is unavailable."
                            draftRecoveryHealth = error == .unsafeStorage
                                ? .requiresRestart(
                                    message: "\(message) Restart Daypost before saving again."
                                )
                                : .failed(message: message)
                        } catch {
                            draftRecoveryStore = nil
                            draftRecoveryRecords = []
                            draftRecoveryHealth = .failed(
                                message: "Local draft recovery is unavailable."
                            )
                        }
                        let appliedBookmark = refreshBookmarkAfterSnapshot
                            ? try AppJournalPreferences.makeJournalRootBookmark(
                                for: validated.url
                            )
                            : validated.bookmarkData
                        return PreparedJournalRoot(
                            validated: validated,
                            repositoryRootID: repositoryRootID,
                            repository: repository,
                            state: state,
                            writerAvailability: writerAvailability,
                            productionAccessController: productionController,
                            productionBackupProvider: productionBackupProvider,
                            productionAccessSnapshot: productionAccess,
                            authoritativeBranchSnapshot: authoritativeBranches,
                            verifiedCreationDates: authoritativeBranches?
                                .verifiedCreationDates(cache: creationDateCache) ?? [:],
                            conflictInboxSnapshot: conflictInboxSnapshot,
                            bookmarkData: appliedBookmark,
                            draftRecoveryStore: draftRecoveryStore,
                            draftRecoveryRecords: draftRecoveryRecords,
                            draftRecoveryHealth: draftRecoveryHealth
                        )
                    }.value
                } catch {
                    errorBox.record(error)
                    throw error
                }
            },
            canCommit: { prepared, _ in
                guard self.rootTransitionPresentationGeneration == presentationGeneration else {
                    return false
                }
                guard !self.hasUnsavedEditorDraft
                        || self.isEditingFirstInstallDraft else {
                    self.statusMessage = "Save or resolve the current draft before switching journals."
                    return false
                }
                guard self.repositorySession?.id == previousRepositorySessionID else {
                    return false
                }
                let candidateRepositorySession: JournalRepositorySession
                do {
                    candidateRepositorySession = try self
                        .makePreparedRepositorySession(prepared)
                } catch {
                    self.statusMessage = error.userSafeDescription
                    return false
                }
                guard self.mutationAdmissionGate.finishTransition(
                    gateTransition,
                    currentSession: candidateRepositorySession.id
                ) else {
                    return false
                }
                authorizedRepositorySession = candidateRepositorySession
                return true
            },
            apply: { prepared, session in
                precondition(
                    self.rootTransitionPresentationGeneration == presentationGeneration,
                    "A superseded root request must never apply prepared state."
                )
                let preservesOfflineDraft = self.hasUnsavedEditorDraft
                    && self.isEditingFirstInstallDraft
                guard let authorizedRepositorySession else {
                    preconditionFailure(
                        "Root state cannot publish without the exact admission-authorized repository session."
                    )
                }
                appliedRepositorySessionID = self.applyPreparedJournalRoot(
                    prepared,
                    rootSession: session,
                    repositorySession: authorizedRepositorySession,
                    status: successStatus
                )
                self.journalRootSessionGeneration = session.rootGeneration
                self.hasUnsavedEditorDraft = preservesOfflineDraft
                appliedRoot = prepared
            }
        )

        switch outcome {
        case .committed(let session):
            discardDeferredPendingRepositoryOperations()
            InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                .rootTransitionCommitted
            )
            precondition(
                appliedRepositorySessionID == repositorySession?.id,
                "Committed root and repository sessions must publish atomically."
            )
            isLoadingEntries = false
            #if os(macOS)
            macAppliedEntryTreeStamps = entryTreeStampsBox.stamps
            #endif
            guard let appliedRoot else { return true }
            InstalledLaunchPerformanceProbe.shared
                .markFirstCanonicalPairVerified(
                    verifiedCount: appliedRoot.state.active.count
                        + appliedRoot.state.trash.count
                )
            if !appliedRoot.state.active.isEmpty
                || !appliedRoot.state.trash.isEmpty {
                isShowingCachedStartupSnapshot = false
                isShowingLegacyStartupProjection = false
            }
            let collections = EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            )
            if !Self.shouldStreamICloudEntries(
                from: appliedRoot.validated.store.rootURL
            ) {
                persistStartupSnapshotIfEligible(
                    state: versionedState,
                    session: session
                )
            }
            startICloudEntryStreamingIfNeeded(session: session)
            loadStartupAccessoriesInBackground(
                from: appliedRoot.validated.store,
                session: session
            )
            scheduleInitialTimelineMediaIndex(for: collections.active)
            let cache = searchCache
            // A streaming iPhone root attaches with an empty prepared state and
            // fills in incrementally. Rebuilding from that empty state would
            // wipe the search index the next launch paints from.
            let isEmptyStreamingAttach = collections.active.isEmpty
                && collections.trash.isEmpty
                && Self.shouldStreamICloudEntries(
                    from: appliedRoot.validated.store.rootURL
                )
            // The iPhone opens empty local Documents only as a placeholder
            // until the iCloud container resolves. Indexing it would claim
            // and wipe the iCloud index on every launch.
            let isDeferredICloudBootstrap = collections.active.isEmpty
                && collections.trash.isEmpty
                && preferences.configuredJournalRoot().map {
                    Self.shouldDeferStoredICloudRootUntilContainerResolution($0.url)
                        && $0.url.standardizedFileURL
                            != appliedRoot.validated.store.rootURL.standardizedFileURL
                } == true
            if !isEmptyStreamingAttach, !isDeferredICloudBootstrap,
               let owner = currentSearchCacheOwner {
                Task { [weak self] in
                    guard let self, self.rootCoordinator.isCurrent(session) else { return }
                    try? await self.runSearchCacheMutation(
                        "Rebuilding search index",
                        pendingAfterSeconds: 5
                    ) {
                        try cache?.rebuild(from: collections.active, owner: owner)
                    }
                }
            }
            if shouldWaitForInitialICloudEntries(collections) {
                startInitialICloudEntryLoadIfNeeded(reason: successStatus)
            } else {
                stopInitialICloudEntryLoad()
            }
            return true

        case .failed:
            _ = mutationAdmissionGate.finishTransition(
                gateTransition,
                currentSession: previousRepositorySessionID
            )
            publishDeferredPendingRepositoryOperationsIfReopened(
                expectedRootSession: previousRootSession,
                expectedRepositorySession: previousRepositorySessionID
            )
            guard rootTransitionPresentationGeneration == presentationGeneration else {
                return false
            }
            isLoadingEntries = previousLoadingState
            statusMessage = errorBox.message ?? "The journal folder could not be opened."
            return false

        case .cancelled, .invalidated, .stale:
            _ = mutationAdmissionGate.finishTransition(
                gateTransition,
                currentSession: previousRepositorySessionID
            )
            publishDeferredPendingRepositoryOperationsIfReopened(
                expectedRootSession: previousRootSession,
                expectedRepositorySession: previousRepositorySessionID
            )
            if rootTransitionPresentationGeneration == presentationGeneration {
                isLoadingEntries = previousLoadingState
            }
            return false
        }
    }

    nonisolated private static var uiTestRootTransitionLoadDelayNanoseconds: UInt64? {
        #if UI_TEST_SUPPORT
        guard let rawValue = ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_ROOT_TRANSITION_LOAD_DELAY_MS"
        ], let milliseconds = UInt64(rawValue) else { return nil }
        return min(milliseconds, 10_000) * 1_000_000
        #else
        return nil
        #endif
    }

    nonisolated private static func shouldStreamICloudEntries(
        from url: URL
    ) -> Bool {
        #if os(iOS)
        return !usesUITestLocalJournalRoot
            && JournalStore.isAppICloudContainerRoot(url)
        #else
        return false
        #endif
    }

    private func recordRootDrainFailure(
        label: String,
        outcome: JournalSessionMutationGate.DrainWaitOutcome
    ) {
        let message: String
        switch outcome {
        case .drained:
            return
        case .cancelled:
            message = "\(label) was cancelled while waiting for journal writes to finish."
        case .timedOut:
            message = "\(label) timed out while waiting for journal writes to finish."
        }
        let operationID = UUID()
        recordJournalMutationState(.running(operationID: operationID, label: label))
        recordJournalMutationState(
            .failed(operationID: operationID, label: label, message: message)
        )
        statusMessage = message
    }

    private func makePreparedRepositorySession(
        _ prepared: PreparedJournalRoot
    ) throws -> JournalRepositorySession {
        let currentGeneration = max(
            repositorySessionGeneration,
            repositorySession?.id.generation ?? 0
        )
        guard currentGeneration < UInt64.max else {
            throw JournalRepositorySessionIdentityError.invalidGeneration
        }
        let mode: JournalRepositoryMode = JournalStore.isAppICloudContainerRoot(
            prepared.validated.store.rootURL
        ) ? .legacyFile : .document
        let sessionID = try JournalRepositorySessionID(
            mode: mode,
            opaqueScopeDigest: prepared.repositoryRootID.opaqueValue,
            repositoryInstanceID: UUID(),
            generation: currentGeneration + 1
        )
        let namespace = try JournalRepositoryNamespace(
            opaqueDigest: prepared.repositoryRootID.opaqueValue,
            legacyRootID: prepared.repositoryRootID
        )
        var capabilities: JournalRepositoryCapabilities = [
            .read,
            .legacyFileProjection,
        ]
        if prepared.writerAvailability == .writable {
            capabilities.insert(.write)
        }
        return JournalRepositorySession(
            repository: prepared.repository,
            id: sessionID,
            namespace: namespace,
            capabilities: capabilities,
            migrationStatus: .constant(.notRequired),
            syncStatus: .constant(.unavailable)
        )
    }

    private func applyPreparedJournalRoot(
        _ prepared: PreparedJournalRoot,
        rootSession: JournalRootSessionIdentity,
        repositorySession preparedRepositorySession: JournalRepositorySession,
        status: String
    ) -> JournalRepositorySessionID {
        precondition(
            rootCoordinator.isCurrent(rootSession),
            "Repository composition must bind to the committed root session."
        )
        resetICloudContainerResolutionState()
        #if UI_TEST_SUPPORT
        resetUITestOrphanedTimelineInventoryState()
        #endif
        resetPhotoLibraryChangeObservationState()
        let attachingICloudIdentityFingerprint = JournalStore
            .isAppICloudContainerRoot(prepared.validated.store.rootURL)
            ? Self.currentICloudIdentityFingerprint()
            : nil
        let retainedStartupState: VersionedJournalState? = {
            guard isShowingCachedStartupSnapshot,
                  prepared.state.active.isEmpty,
                  prepared.state.trash.isEmpty,
                  Self.shouldStreamICloudEntries(
                    from: prepared.validated.store.rootURL
                  ),
                  // A projection painted while signed out (or before a
                  // switch) belongs to the account it was verified for. The
                  // stream would otherwise adopt those rows as this
                  // account's, display them and save them under it.
                  JournalICloudIdentityBinding.stateMayFollow(
                    bound: journalStateICloudIdentityFingerprint,
                    current: attachingICloudIdentityFingerprint
                  )
            else { return nil }
            return versionedState
        }()
        journalStateICloudIdentityFingerprint = attachingICloudIdentityFingerprint
        mediaRefreshTask?.cancel()
        mediaHydrationTask?.cancel()
        iCloudEntryHydrationCoordinator?.stop()
        iCloudEntryHydrationCoordinator = nil
        iCloudVerifiedStorageIDs = []
        firstInstallDraftCloudProtectionGenerationByEntryID.removeAll()
        lastPublishedFirstInstallDraftGenerations.removeAll()
        cancelProductionWritingPreparation()
        cancelTimelineMediaIndexing()
        cancelPendingRepositoryReconciliations()
        discardDeferredPendingRepositoryOperations()
        pendingRepositoryReconciliationTasks.removeAll()
        stopInitialICloudEntryLoad()
        store = prepared.validated.store
        timelineCatalogPublisher = JournalStore.isAppICloudContainerRoot(
            prepared.validated.store.rootURL
        )
            ? JournalTimelineCatalogPublisher(
                rootURL: prepared.validated.store.rootURL
            )
            : nil
        precondition(
            preparedRepositorySession.namespace.legacyRootID
                == prepared.repositoryRootID,
            "Prepared root and repository namespace must match."
        )
        precondition(
            preparedRepositorySession.id.generation
                > repositorySessionGeneration,
            "Prepared repository session generation must advance monotonically."
        )
        repositorySessionGeneration = preparedRepositorySession.id.generation
        repositorySession = preparedRepositorySession
        productionAccessController = prepared.productionAccessController
        liveProductionWriter = nil
        productionBackupProvider = prepared.productionBackupProvider
        productionAccessSnapshot = prepared.productionAccessSnapshot
        setAuthoritativeBranchSnapshot(
            prepared.authoritativeBranchSnapshot,
            creationDates: prepared.verifiedCreationDates
        )
        resolvingAuthoritativeBranchEntryID = nil
        conflictInboxSnapshot = prepared.conflictInboxSnapshot
        journalRepositoryRootID = prepared.repositoryRootID
        draftRecoveryStore = prepared.draftRecoveryStore
        draftRecoveryRecords = prepared.draftRecoveryRecords
        draftRecoveryHealth = prepared.draftRecoveryHealth
        publishDraftRecoveryChange()
        // Presentation metadata belongs to one journal root. Never let a
        // catalog or legacy index from the previous root filter the newly
        // prepared root while its own streaming receiver is attaching.
        timelineCatalogEntriesByStorageID = [:]
        hasLoadedTimelineCatalog = false
        timelineInventoryEntriesByStorageID = [:]
        timelineCatalogPendingStorageIDs = []
        iCloudActiveInventoryStorageIDs = []
        iCloudTrashInventoryStorageIDs = []
        didReceiveCompleteICloudInventory = false
        iCloudTextHydrationCompleted = 0
        iCloudTextHydrationTotal = 0
        iCloudTextHydrationUnreadable = 0
        iCloudTextHydrationMissing = 0
        iCloudMissingStorageIDs = []
        versionedState = retainedStartupState ?? prepared.state
        unverifiedRetainedStartupStorageIDs = []
        localCommitSequenceByStorageID = [:]
        if let retainedStartupState {
            let retainedStorageIDs = (
                retainedStartupState.active + retainedStartupState.trash
            ).map(\.locator.storageBasename)
            timelineCatalogPendingStorageIDs.formUnion(retainedStorageIDs)
            unverifiedRetainedStartupStorageIDs = Set(retainedStorageIDs)
        }
        repositoryWriterAvailability = prepared.writerAvailability
        isShowingTrash = false
        isShowingTodayMemories = false
        customTemplates = []
        locationNames = []
        clearEntrySelection()
        applyReloadedCollections(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            ),
            verifiedCanonical: retainedStartupState == nil
        )
        scheduleMissingEntryRecoveryImportIfNeeded()

        preferences.applyJournalRoot(
            intent: prepared.validated.defaultsIntent,
            url: prepared.validated.url,
            bookmarkData: prepared.bookmarkData
        )
        entryLoadError = nil
        if let writerUnavailableReason = prepared.writerAvailability.unavailableReason {
            journalFolderHealth = .readOnly(writerUnavailableReason, clock.now())
            statusMessage = "Journal loaded read-only"
        } else {
            journalFolderHealth = .checking
            statusMessage = status
        }
        scheduleFirstInstallDraftCloudReconciliation()
        return preparedRepositorySession.id
    }

    func setJournalRoot(_ url: URL) async {
        do {
            guard !Self.isProtectedOfficialJournalRoot(url) else {
                throw JournalAppIOError.protectedOfficialJournalRoot
            }
            let bookmark = try preferences.makeJournalRootBookmark(for: url)
            let didTransition = await transitionJournalRoot(
                to: url,
                bookmarkData: bookmark,
                defaultsIntent: .customBookmark,
                allowsMissingManagedRoot: false,
                successStatus: "Journal folder set"
            )
            if didTransition {
                scheduleProductionWritingPreparation()
            }
        } catch {
            statusMessage = error.userSafeDescription
        }
    }

    func resetJournalRoot() async {
        let defaultRoot = Self.defaultJournalRootURL()
        let didTransition = await transitionJournalRoot(
            to: defaultRoot,
            bookmarkData: nil,
            defaultsIntent: .resetToDefault,
            allowsMissingManagedRoot: true,
            successStatus: "Journal folder reset"
        )
        if didTransition {
            scheduleProductionWritingPreparation()
        }
    }

    @discardableResult
    func retryICloudJournalRootIfNeeded(reason: String) async -> Bool {
        #if os(iOS)
        guard !isFreeProvisioningBuild else { return true }
        // Never resolve the ubiquity container from App.init or the main
        // thread. A production-signed session can legitimately return nil
        // until File Provider has attached the signed container.
        if rootCoordinator.snapshot().currentSession != nil,
           JournalStore.isAppICloudContainerRoot(store.rootURL) {
            return true
        }
        guard let appICloudRoot = await Self.resolveAppICloudRootURLOffMain(timeoutSeconds: 3) else {
            if JournalStore.isAppICloudContainerRoot(store.rootURL) {
                return true
            }
            if isShowingCachedStartupSnapshot {
                entryLoadError = "iCloud Drive is still connecting. Showing the last synced copy."
                journalFolderHealth = .readOnly(
                    entryLoadError ?? "Connecting to iCloud Drive",
                    clock.now()
                )
                statusMessage = "Showing last synced journal while iCloud connects"
            } else {
                await markICloudJournalUnavailable()
            }
            return false
        }
        return await transitionToResolvedAppICloudRoot(appICloudRoot)
        #else
        return true
        #endif
    }

    func resumeBackgroundICloudSyncIfNeeded() {
        #if os(iOS)
        iCloudContainerAttachRetryAttempt = 0
        scheduleICloudContainerAttachmentIfNeeded()
        #endif
    }

    // MARK: Journals (issue #8)

    var activeJournals: [JournalBook] { journalLibrary.activeJournals }

    var hasMultipleJournals: Bool { journalLibrary.hasMultipleJournals }

    /// The journal new entries go to: the one being browsed, else the default.
    var newEntryDefaultJournalID: String {
        if case let .journal(id) = journalLibrary.validated(journalScope) {
            return id
        }
        return JournalBook.defaultID
    }

    var currentScopeJournal: JournalBook? {
        guard case let .journal(id) = journalLibrary.validated(journalScope) else { return nil }
        return journalLibrary.journal(id: id)
    }

    func journal(for entry: JournalEntry) -> JournalBook? {
        journalLibrary.journal(
            id: journalLibrary.journalID(forMembershipKey: entry.journalMembershipKey)
        )
    }

    func journalName(for entry: JournalEntry) -> String {
        journal(for: entry)?.name ?? JournalLibrary.defaultJournalName
    }

    /// Active (not trashed) entries in a journal, including local drafts.
    func entryCount(inJournal journalID: String) -> Int {
        let canonicalKeys = entries.map(\.journalMembershipKey)
        let draftKeys = firstInstallDrafts
            .filter { !$0.isTrashed && $0.hasUserVisibleContent }
            .map { $0.entryID.description }
        return Set(canonicalKeys + draftKeys)
            .filter { journalLibrary.journalID(forMembershipKey: $0) == journalID }
            .count
    }

    func selectJournalScope(_ scope: JournalScope) {
        journalScope = journalLibrary.validated(scope)
    }

    /// Re-reads a root-level journal file another device changed (or that
    /// timed out at launch). Off the main actor and without the launch
    /// timeout; a failed read keeps what is shown instead of emptying it.
    private func reloadICloudRootFile(_ file: ICloudJournalRootFile) async {
        let store = store
        switch file {
        case .journalLibrary:
            await reloadJournalLibraryIfChanged()
        case .templates:
            let loaded = try? await Task.detached(priority: .utility) {
                try store.loadTemplates()
            }.value
            guard let loaded,
                  store.rootURL == self.store.rootURL,
                  loaded != customTemplates
            else { return }
            customTemplates = loaded
        case .locationNames:
            let loaded = try? await Task.detached(priority: .utility) {
                try store.loadLocationNames()
            }.value
            guard let loaded,
                  store.rootURL == self.store.rootURL,
                  loaded != locationNames
            else { return }
            locationNames = loaded
        }
    }

    func reloadJournalLibraryIfChanged() async {
        let store = store
        let url = store.journalLibraryURL()
        let modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        guard modifiedAt != journalLibraryModifiedAt || modifiedAt == nil && journalLibraryModifiedAt != nil else {
            return
        }
        let loaded = try? await Task.detached(priority: .utility) {
            try store.loadJournalLibrary()
        }.value
        // Only a successful read marks this version handled: a file iCloud
        // has not downloaded yet must be read again on the next tick.
        guard store.rootURL == self.store.rootURL, let loaded else { return }
        journalLibraryModifiedAt = modifiedAt
        let merged = loaded.merged(with: journalLibrary)
        journalLibrary = merged
        journalScope = journalLibrary.validated(journalScope)
        // The copy iCloud kept lacks something this device knows (it chose
        // the other device's file): write the union back so both converge
        // instead of losing this side on the next launch.
        let rootScope = pendingJournalAssignmentRootScope
        let diskLacksKnownChanges = Set(merged.journals) != Set(loaded.journals)
            || merged.memberships != loaded.memberships
        if diskLacksKnownChanges,
           !pendingJournalAssignments.contains(where: { $0.applies(toRootScope: rootScope) }),
           canMutateJournal {
            _ = try? await updateJournalLibrary("Merging journals") { _ in }
        }
    }

    private func updateJournalLibrary(
        _ label: String,
        _ change: @escaping @Sendable (inout JournalLibrary) throws -> Void
    ) async throws -> JournalLibrary {
        let store = store
        let known = journalLibrary
        let updated = try await runJournalMutation(
            label,
            store: store,
            pendingAfterSeconds: 5
        ) {
            try store.updateJournalLibrary(merging: known, change)
        }
        guard store.rootURL == self.store.rootURL else { return updated }
        journalLibrary = updated
        journalLibraryModifiedAt = (try? store.journalLibraryURL()
            .resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate
        return updated
    }

    @discardableResult
    func createJournal(named name: String) async -> JournalBook? {
        let id = UUID().uuidString.lowercased()
        let now = clock.now()
        do {
            let updated = try await updateJournalLibrary("Creating journal") { library in
                try library.createJournal(named: name, id: id, now: now)
            }
            let created = updated.journal(id: id)
            statusMessage = "Created journal \(created?.name ?? name)"
            return created
        } catch JournalLibraryError.emptyName {
            statusMessage = "A journal needs a name"
            postUserNotice("A journal needs a name")
            return nil
        } catch {
            statusMessage = error.userSafeDescription
            postUserNotice(error.userSafeDescription)
            return nil
        }
    }

    @discardableResult
    func renameJournal(id: String, to name: String) async -> Bool {
        let now = clock.now()
        do {
            _ = try await updateJournalLibrary("Renaming journal") { library in
                try library.renameJournal(id: id, to: name, now: now)
            }
            return true
        } catch JournalLibraryError.emptyName {
            statusMessage = "A journal needs a name"
            postUserNotice("A journal needs a name")
            return false
        } catch {
            statusMessage = error.userSafeDescription
            postUserNotice(error.userSafeDescription)
            return false
        }
    }

    /// Deleting a journal needs the complete, writable journal in memory.
    var canDeleteJournals: Bool {
        canMutateJournal && !isLoadingJournal && !isShowingCachedStartupSnapshot
    }

    /// Entries that would go to Trash if this journal were deleted.
    func entriesToTrashWhenDeletingJournal(id: String) -> [JournalEntry] {
        entries.filter {
            journalLibrary.journalID(forMembershipKey: $0.journalMembershipKey) == id
        }
    }

    /// Moves the journal's entries to Trash (restorable), then removes the
    /// journal. Restored entries return to the default journal.
    @discardableResult
    func deleteJournal(id: String) async -> Bool {
        guard id != JournalBook.defaultID, journalLibrary.journal(id: id) != nil else {
            return false
        }
        // The entries to trash come from the in-memory list, so it must be
        // the whole, live journal: rows still arriving would fall into the
        // default journal, and placeholders (or a read-only journal) make
        // the trash move refuse after drafts were already trashed.
        guard canDeleteJournals else {
            statusMessage = "Wait for the journal to finish syncing, then try again."
            postUserNotice("Wait for the journal to finish syncing, then try again.")
            return false
        }
        // Once loading is done, a row without a canonical file behind it (a
        // catalog placeholder that never downloaded) cannot be trashed; it
        // falls back to the default journal instead of blocking the delete.
        let doomed = entriesToTrashWhenDeletingJournal(id: id).filter {
            versionedState.entry(storageID: $0.id) != nil
        }
        let drafts = firstInstallDrafts.filter {
            !$0.isTrashed
                && journalLibrary.journalID(forMembershipKey: $0.entryID.description) == id
        }
        if !doomed.isEmpty {
            guard await moveEntriesToTrash(ids: doomed.map(\.id)) else { return false }
        }
        let now = clock.now()
        do {
            _ = try await updateJournalLibrary("Deleting journal") { library in
                try library.deleteJournal(id: id, now: now)
            }
            journalScope = journalLibrary.validated(journalScope)
            // Local drafts go last: if anything above fails, nothing of this
            // device's unsynced writing has moved yet.
            for draft in drafts {
                await moveFirstInstallDraftToTrash(draft)
            }
            return true
        } catch {
            statusMessage = error.userSafeDescription
            postUserNotice(error.userSafeDescription)
            return false
        }
    }

    func assignEntry(membershipKey: String, toJournal journalID: String) async {
        let now = clock.now()
        if canMutateJournal {
            do {
                _ = try await updateJournalLibrary("Moving entry") { library in
                    try library.assign(membershipKey: membershipKey, toJournal: journalID, now: now)
                }
                return
            } catch JournalLibraryError.unknownJournal {
                statusMessage = "That journal no longer exists."
                return
            } catch {
                // Fall through: keep the choice on this device until the
                // journal folder accepts writes again.
            }
        }
        guard journalLibrary.journal(id: journalID) != nil else { return }
        let key = JournalLibrary.normalizedMembershipKey(membershipKey)
        let rootScope = pendingJournalAssignmentRootScope
        // The newest choice for an entry in this folder replaces older ones.
        var pending = pendingJournalAssignments.filter {
            !(JournalLibrary.normalizedMembershipKey($0.membershipKey) == key
                && $0.applies(toRootScope: rootScope))
        }
        pending.append(
            JournalPendingAssignment(
                membershipKey: key,
                journalID: journalID,
                chosenAt: now,
                rootScope: rootScope
            )
        )
        pendingJournalAssignments = pending
        applyPendingJournalAssignments()
    }

    /// A conflict or recovery copy is the same writing as its source under a
    /// new logical ID, so it is filed in the source's journal instead of
    /// falling back to the default one.
    private func fileCopyInSourceJournal(
        copyID: EntryID,
        sourceMembershipKey: String?
    ) async {
        guard let sourceMembershipKey else { return }
        let journalID = journalLibrary.journalID(
            forMembershipKey: JournalLibrary.normalizedMembershipKey(sourceMembershipKey)
        )
        guard journalID != JournalBook.defaultID,
              journalLibrary.journalID(forMembershipKey: copyID.description) != journalID
        else { return }
        await assignEntry(membershipKey: copyID.description, toJournal: journalID)
    }

    /// Entry → journal choices made while the journal folder was read-only
    /// (for example before iCloud attached on a new install).
    private var pendingJournalAssignments: [JournalPendingAssignment] {
        get { preferences.pendingJournalAssignments }
        set { preferences.setPendingJournalAssignments(newValue) }
    }

    /// Pending choices belong to the journal folder they were made in.
    private var pendingJournalAssignmentRootScope: String {
        JournalStore.canonicalRootIdentity(for: store.rootURL)
    }

    private func applyPendingJournalAssignments() {
        let rootScope = pendingJournalAssignmentRootScope
        let pending = pendingJournalAssignments.filter {
            $0.applies(toRootScope: rootScope)
        }
        guard !pending.isEmpty else { return }
        var library = journalLibrary
        for item in pending {
            try? library.applyPendingAssignment(item)
        }
        journalLibrary = library
    }

    private func flushPendingJournalAssignmentsIfPossible() async {
        let rootScope = pendingJournalAssignmentRootScope
        let pending = pendingJournalAssignments.filter {
            $0.applies(toRootScope: rootScope)
        }
        guard !pending.isEmpty, canMutateJournal else { return }
        do {
            // Each choice keeps the time it was made, so a move made later
            // on another device still wins the merge everywhere.
            _ = try await updateJournalLibrary("Saving journal choices") { library in
                for item in pending {
                    // Only an unknown (deleted) journal throws; dropping that
                    // choice is harmless.
                    try? library.applyPendingAssignment(item)
                }
            }
            // Clear only what was flushed: choices made meanwhile, or in
            // another journal folder, stay pending.
            let flushed = Set(pending)
            pendingJournalAssignments = pendingJournalAssignments.filter {
                !flushed.contains($0)
            }
        } catch {
            // Try again on the next safety tick.
        }
    }

    /// Per-journal answer to "would deleting the app lose this journal?".
    func journalSafetyStatus(forJournal journalID: String) -> JournalSafetyStatus {
        #if UI_TEST_SUPPORT
        if let forced = uiTestForcedJournalSafetyStatus {
            return forced
        }
        #endif
        var inputs = journalSafetyInputs
        let drafts = journalDraftSafetyCounts {
            journalLibrary.journalID(forMembershipKey: $0.entryID.description) == journalID
        }
        let checkpoints = journalCheckpointsOnlyOnThisDevice.filter {
            journalLibrary.journalID(
                forMembershipKey: $0.canonical.entry.journalMembershipKey
            ) == journalID
        }.count
        inputs.unprotectedLocalDraftCount = drafts.unprotected + checkpoints
        inputs.pendingLocalDraftCount = drafts.pending
        if let scan = journalICloudUploadScan {
            let journalStorageIDs = Set(
                entries.filter {
                    journalLibrary.journalID(forMembershipKey: $0.journalMembershipKey) == journalID
                }.map(\.id)
            )
            inputs.uploadScan = scan.restricted(toEntryStorageIDs: journalStorageIDs)
            inputs.hasUnscannedLocalWrites = journalEntriesWrittenSinceScan.keys
                .contains(where: journalStorageIDs.contains)
        }
        return JournalSafetyEvaluator.evaluate(inputs)
    }

    // MARK: Journal safety (issue #4)

    /// Answers "would anything be lost if this device disappeared now?" from
    /// live journal state plus the latest iCloud upload scan.
    var journalSafetyStatus: JournalSafetyStatus {
        #if UI_TEST_SUPPORT
        if let forced = uiTestForcedJournalSafetyStatus {
            return forced
        }
        #endif
        return JournalSafetyEvaluator.evaluate(journalSafetyInputs)
    }

    func journalSafetyStatus(
        for scope: JournalSafetyScope,
        openEntrySave: JournalOpenEntrySaveState = .settled
    ) -> JournalSafetyStatus {
        switch scope {
        case .library: journalSafetyStatus
        case .journal(let journalID): journalSafetyStatus(forJournal: journalID)
        case .editor(let entryID):
            journalSafetyStatus(forEditing: entryID, openEntrySave: openEntrySave)
        }
    }

    /// Names of the entries that `scope` reports as only on this device.
    func journalEntryNamesOnlyOnThisDevice(
        for scope: JournalSafetyScope
    ) -> [String] {
        let now = clock.now()
        let draftNames = zip(journalEntriesOnlyOnThisDevice, journalEntriesOnlyOnThisDeviceNames)
            .filter { record, _ in
                // A draft on its way to iCloud is syncing, not at risk.
                guard !isLocalDraftOnItsWayToICloud(record, now: now) else {
                    return false
                }
                switch scope {
                case .library:
                    return true
                case .journal(let journalID):
                    return journalLibrary.journalID(
                        forMembershipKey: record.entryID.description
                    ) == journalID
                case .editor(let entryID):
                    return record.entryID == entryID
                }
            }
            .map(\.1)
        let checkpointNames = journalCheckpointsOnlyOnThisDevice
            .filter { checkpoint in
                switch scope {
                case .library:
                    true
                case .journal(let journalID):
                    journalLibrary.journalID(
                        forMembershipKey: checkpoint.canonical.entry.journalMembershipKey
                    ) == journalID
                case .editor:
                    // The editor's scope counts only first-install drafts.
                    false
                }
            }
            .map { checkpoint in
                Self.localOnlyEntryName(
                    title: checkpoint.record.title,
                    body: checkpoint.record.body,
                    date: checkpoint.record.date
                )
            }
        return draftNames + checkpointNames
    }

    /// The editor's answer for the entry it shows: an entry written before
    /// iCloud was ready is local-only until its recovery copy lands, and the
    /// entry's own unsaved or failed save outranks journal-wide reassurance.
    func journalSafetyStatus(
        forEditing entryID: EntryID?,
        openEntrySave: JournalOpenEntrySaveState = .settled
    ) -> JournalSafetyStatus {
        #if UI_TEST_SUPPORT
        if let forced = uiTestForcedJournalSafetyStatus {
            return forced
        }
        #endif
        // The editor answers for the open entry: journal-wide signals still
        // apply, but other entries' drafts and uploads do not make this one
        // look unsafe (the same answer as its list badge).
        var inputs = journalSafetyInputs
        inputs.openEntrySave = openEntrySave
        let drafts = entryID.map { id in
            journalDraftSafetyCounts { $0.entryID == id }
        } ?? (unprotected: 0, pending: 0)
        inputs.unprotectedLocalDraftCount = drafts.unprotected
        inputs.pendingLocalDraftCount = drafts.pending
        let storageID = entryID.flatMap {
            versionedState.entry(logicalID: $0)?.locator.storageBasename
        } ?? selectedEntry.id
        if let scan = journalICloudUploadScan {
            inputs.uploadScan = scan.restricted(
                toEntryStorageIDs: [storageID],
                includingSharedFiles: false
            )
        }
        inputs.hasUnscannedLocalWrites = journalEntriesWrittenSinceScan[storageID] != nil
        return JournalSafetyEvaluator.evaluate(inputs)
    }

    /// The list badge for one entry, in the header's icon language. Nil only
    /// when this build does not use iCloud or the row is not writing in use.
    func entrySyncState(for entry: JournalEntry) -> JournalEntrySyncState? {
        #if UI_TEST_SUPPORT
        if let forced = uiTestForcedJournalSafetyStatus {
            return JournalEntrySyncState(level: forced.level)
        }
        #endif
        // Trash rows stay quiet: the badge answers for writing in use.
        guard journalUsesICloud, !entry.sidecar.isTrashed else { return nil }
        if isTimelinePlaceholder(entry) { return .downloading }
        var storageID = entry.id
        if let draft = firstInstallDrafts.first(where: {
            $0.entryID.description == entry.id
        }) {
            guard draft.hasUserVisibleContent, !draft.isTrashed else { return nil }
            let canonical = versionedState.entry(logicalID: draft.entryID)
            if draft.isOnlyOnThisDevice(
                committedCanonical: canonical,
                hasCurrentCloudRecoveryCopy: isFirstInstallDraftProtectedInICloud(
                    entryID: draft.entryID
                )
            ) {
                _ = journalSafetyClockGeneration
                return isLocalDraftOnItsWayToICloud(draft, now: clock.now())
                    ? .uploading
                    : .onlyOnThisDevice
            }
            // Its recovery copy is in iCloud; it is still being added to
            // the journal itself.
            guard let canonical else { return .uploading }
            storageID = canonical.locator.storageBasename
        }
        // Edits held in an app-local checkpoint while writing is paused.
        if !draftRecoveryRecords.isEmpty,
           let logicalID = versionedState.logicalID(storageID: storageID),
           draftRecoveryRecords.contains(where: {
               $0.entryID == logicalID && !$0.marksCleanBaseline
           }) {
            return .onlyOnThisDevice
        }
        let upload = JournalEntryUploadState.resolve(
            storageID: storageID,
            isJournalInICloud: hasICloudAccount
                && JournalStore.isAppICloudContainerRoot(store.rootURL)
                && !isOfficialICloudJournalUnavailable,
            scan: journalICloudUploadScan,
            hasLocalWriteSinceScan: journalEntriesWrittenSinceScan[storageID] != nil,
            isNetworkOffline: isNetworkOffline
        )
        switch upload {
        case .inICloud: return .inICloud
        case .uploading: return .uploading
        case .onlyOnThisDevice: return .onlyOnThisDevice
        }
    }

    /// Drafts whose writing exists only on this device right now: they have
    /// content, are not in Trash, have not been committed to the iCloud
    /// journal with matching content, and have no confirmed iCloud recovery
    /// copy. A draft record can outlive its commit by a long time (it stays
    /// until the receive path confirms the iCloud pair), so "still has a
    /// draft record" alone must not count as local-only.
    var journalEntriesOnlyOnThisDevice: [JournalFirstInstallDraftRecord] {
        let currentFingerprint = Self.currentICloudIdentityFingerprint()
        return firstInstallDrafts.filter { record in
            // Another account's draft can never upload into this journal;
            // promising that would be false. It stays on disk (hidden) and
            // syncs again under its own account.
            !Self.isFirstInstallDraft(
                record,
                fromOtherICloudAccountThan: currentFingerprint
            ) && record.isOnlyOnThisDevice(
                committedCanonical: versionedState.entry(logicalID: record.entryID),
                hasCurrentCloudRecoveryCopy: isFirstInstallDraftProtectedInICloud(
                    entryID: record.entryID
                )
            )
        }
    }

    /// Paused edits of existing entries that only an app-local checkpoint
    /// holds (newest per entry). These are excluded from device backup, so
    /// they are as much at risk as an unsynced draft. The open editor's own
    /// checkpoint is left out while it can save: its autosave promotes it.
    private var journalCheckpointsOnlyOnThisDevice: [(
        record: JournalDraftRecoveryRecord,
        canonical: VersionedEntry
    )] {
        guard let rootID = journalRepositoryRootID,
              !draftRecoveryRecords.isEmpty else { return [] }
        let localDraftIDs = Set(firstInstallDrafts.map(\.entryID))
        let canSave = canMutateJournal
        var newestByEntryID: [EntryID: (
            record: JournalDraftRecoveryRecord,
            canonical: VersionedEntry
        )] = [:]
        for record in draftRecoveryRecords {
            // A checkpoint of an entry that is now in Trash has no editor to
            // resolve it in; the trashed entry itself is in iCloud.
            guard record.rootID == rootID,
                  let entryID = record.entryID,
                  !localDraftIDs.contains(entryID),
                  let canonical = versionedState.entry(logicalID: entryID),
                  !canonical.entry.sidecar.isTrashed,
                  !(canSave && isDraftRecoveryCheckpointOwnedByMountedEditor(record)),
                  record.holdsWritingMissingFrom(
                    canonical: canonical,
                    conflictCopy: versionedState.entry(
                        logicalID: EntryID.recoveryConflictCopy(
                            editorInstanceID: record.editorInstanceID
                        )
                    )
                  )
            else { continue }
            if let existing = newestByEntryID[entryID],
               existing.record.updatedAt >= record.updatedAt {
                continue
            }
            newestByEntryID[entryID] = (record, canonical)
        }
        return newestByEntryID.values.sorted {
            $0.record.updatedAt > $1.record.updatedAt
        }
    }

    /// Display names for the local-only entries, for the status page.
    var journalEntriesOnlyOnThisDeviceNames: [String] {
        journalEntriesOnlyOnThisDevice.map { record in
            Self.localOnlyEntryName(
                title: record.title,
                body: record.body,
                date: record.date
            )
        }
    }

    private static func localOnlyEntryName(
        title: String,
        body: String,
        date: Date
    ) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty { return trimmedTitle }
        let firstLine = body
            .split(whereSeparator: \.isNewline)
            .first
            .map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        return firstLine.isEmpty
            ? DateFormatting.dayString(from: date)
            : String(firstLine.prefix(40))
    }

    /// A draft bound to a different iCloud account than the signed-in one.
    /// An unknown current account (signed out) never hides anything.
    nonisolated private static func isFirstInstallDraft(
        _ record: JournalFirstInstallDraftRecord,
        fromOtherICloudAccountThan currentFingerprint: String?
    ) -> Bool {
        guard let bound = record.iCloudIdentityFingerprint,
              let currentFingerprint else { return false }
        return bound != currentFingerprint
    }

    /// A local-only draft whose earlier version already has an iCloud copy:
    /// only its newest edits are still on the way. Typing between two
    /// recovery-copy passes must read as syncing, not "would be lost".
    private func hasEarlierICloudCopy(_ record: JournalFirstInstallDraftRecord) -> Bool {
        (firstInstallDraftCloudProtectionGenerationByEntryID[record.entryID] ?? 0) > 0
    }

    /// A local-only draft that is on its way to iCloud rather than stuck: an
    /// earlier version is already there, or it was just written while iCloud
    /// can take it (a new entry gets its first copy within a second or two;
    /// flashing "Not backed up" first teaches people to ignore the icon).
    private func isLocalDraftOnItsWayToICloud(
        _ record: JournalFirstInstallDraftRecord,
        now: Date
    ) -> Bool {
        guard hasICloudAccount, !isNetworkOffline else { return false }
        if hasEarlierICloudCopy(record) { return true }
        // Already committed to the iCloud journal: until launch streams that
        // entry back in, the record cannot be matched to it, which made every
        // launch after a backlog promotion flash "Not backed up".
        if record.canonicalCommit != nil,
           JournalStore.isAppICloudContainerRoot(store.rootURL) {
            return true
        }
        return JournalStore.isAppICloudContainerRoot(store.rootURL)
            && !isOfficialICloudJournalUnavailable
            && now.timeIntervalSince(record.updatedAt) < Self.journalDraftFirstCopyGraceSeconds
    }

    /// Local-only drafts matching `include`, split into those with no iCloud
    /// copy (a definite risk) and those on their way.
    private func journalDraftSafetyCounts(
        where include: (JournalFirstInstallDraftRecord) -> Bool
    ) -> (unprotected: Int, pending: Int) {
        // A draft's grace period ends on the clock; re-read when it does.
        _ = journalSafetyClockGeneration
        let now = clock.now()
        var counts = (unprotected: 0, pending: 0)
        for record in journalEntriesOnlyOnThisDevice where include(record) {
            if isLocalDraftOnItsWayToICloud(record, now: now) {
                counts.pending += 1
            } else {
                counts.unprotected += 1
            }
        }
        return counts
    }

    /// A short, plain line for the writer blocker behind "Not backed up";
    /// nil when the reason is not a writer blocker. The full technical
    /// message stays under Details.
    var journalSafetyAttentionSummary: String? {
        guard entryLoadError == nil, !canMutateJournal else { return nil }
        return productionAccessSnapshot?.blockers.first?.plainMessage
    }

    var journalUsesICloud: Bool {
        #if os(iOS)
        if isFreeProvisioningBuild { return false }
        if usesUITestFirstInstallOfflineFixture { return true }
        #endif
        return !Self.usesUITestLocalJournalRoot
    }

    /// A normal launch connects well within this; past it, risk signals
    /// outrank "connecting" and Try Again is offered.
    private static let journalSafetyConnectingStallSeconds =
        JournalWriterSafetyHold.limitSeconds
    /// Uploads still pending this long after the last local write, while
    /// online, are stuck rather than slow.
    private static let journalSafetyUploadStallSeconds: TimeInterval = 300
    /// A new draft normally has its first iCloud copy within a second or
    /// two; only one still without a copy after this is reported at risk.
    private static let journalDraftFirstCopyGraceSeconds: TimeInterval = 10

    private var journalSafetyInputs: JournalSafetyInputs {
        // Answers that depend on elapsed time are re-read when a limit passes.
        _ = journalSafetyClockGeneration
        let now = clock.now()
        // A writer that worked a moment ago and is being refreshed (writing
        // access updating, a promotion swapping the writer) still counts as
        // working: that refresh alone must not flash "Not backed up".
        let isWriterAvailable = canMutateJournal || isJournalWriterSettling(now: now)
        let isConnecting = isJournalSafetyConnecting(writerAvailable: isWriterAvailable)
        let needsAttention = needsJournalFolderSetup
            || entryLoadError != nil
            || !isWriterAvailable
        let setupReasons = [
            productionAccessSnapshot?.blockers.first?.userMessage,
            lastProductionSetupFailure,
        ].compactMap { $0 }
        let attentionMessage: String? = needsAttention
            ? (entryLoadError
                ?? (setupReasons.isEmpty ? nil : setupReasons.joined(separator: " "))
                ?? "LocalJournal couldn't finish connecting this journal to iCloud. (\(writerUnavailableDiagnostic))")
            : nil
        let drafts = journalDraftSafetyCounts { _ in true }
        let connectingStalled = journalSafetyConnectingSince.map {
            now.timeIntervalSince($0) >= Self.journalSafetyConnectingStallSeconds
        } ?? false
        return JournalSafetyInputs(
            usesICloud: journalUsesICloud,
            hasICloudAccount: hasICloudAccount,
            isICloudJournalAttached: JournalStore.isAppICloudContainerRoot(store.rootURL)
                && !isOfficialICloudJournalUnavailable,
            isConnecting: isConnecting,
            isConnectingStalled: isConnecting && connectingStalled,
            isOffline: isNetworkOffline,
            unprotectedLocalDraftCount: drafts.unprotected
                + journalCheckpointsOnlyOnThisDevice.count,
            pendingLocalDraftCount: drafts.pending,
            attentionMessage: attentionMessage,
            uploadScan: journalICloudUploadScan,
            hasUnscannedLocalWrites: hasUnscannedJournalWrites,
            isUploadStalled: journalUploadStallDeadline.map { now >= $0 } ?? false,
            lastConfirmedProtectedAt: journalLastConfirmedProtectedAt
        )
    }

    /// Attaching, loading and first-time writer preparation are the normal
    /// start of every launch. Re-preparing a writer that already worked is
    /// not "connecting": the journal is as safe as it was a moment ago. A
    /// writer still missing after the connecting limit is reported however
    /// often its preparation retries, so retries cannot make it flicker.
    private func isJournalSafetyConnecting(writerAvailable: Bool) -> Bool {
        isLoadingJournal || journalWriterSafetyHold.isPreparing(
            isWriterAvailable: writerAvailable,
            isUpdating: isUpdatingProductionAccess,
            now: clock.now()
        )
    }

    private func isJournalWriterSettling(now: Date) -> Bool {
        journalWriterSafetyHold.isSettling(isWritable: canMutateJournal, now: now)
    }

    /// The journal was committed to after the latest scan started, so that
    /// scan cannot vouch for the newest files.
    private var hasUnscannedJournalWrites: Bool {
        guard let writtenAt = journalLastLocalWriteAt,
              let scan = journalICloudUploadScan else { return false }
        return writtenAt > scan.scannedAt
    }

    /// Pending uploads are measured from the later of when they were first
    /// seen and the last local write: new writing restarts the upload, so a
    /// long writing session never reads as a stuck upload.
    private var journalUploadStallDeadline: Date? {
        guard let since = journalSafetyUploadPendingSince else { return nil }
        return max(since, journalLastLocalWriteAt ?? since)
            .addingTimeInterval(Self.journalSafetyUploadStallSeconds)
    }

    private func noteJournalWriterAvailabilityChange(
        from previous: JournalRepositoryWriterAvailability
    ) {
        let now = clock.now()
        updateJournalWriterSafetyHold {
            $0.writerAvailabilityChanged(
                isWritable: repositoryWriterAvailability == .writable,
                wasWritable: previous == .writable,
                isPreparing: isUpdatingProductionAccess,
                now: now
            )
        }
        scheduleJournalSafetyClockWake()
    }

    private func noteJournalWriterRefreshChanged() {
        let now = clock.now()
        updateJournalWriterSafetyHold {
            $0.preparationChanged(
                isPreparing: isUpdatingProductionAccess,
                isWritable: canMutateJournal,
                isLoading: isLoadingJournal,
                now: now
            )
        }
        scheduleJournalSafetyClockWake()
    }

    /// Republishes the hold only when it changed, so views are not
    /// invalidated on every timer refresh.
    private func updateJournalWriterSafetyHold(
        _ update: (inout JournalWriterSafetyHold) -> Void
    ) {
        var hold = journalWriterSafetyHold
        update(&hold)
        if hold != journalWriterSafetyHold {
            journalWriterSafetyHold = hold
        }
    }

    /// Starts or ends the connecting and pending-upload spells the stall
    /// limits measure, then wakes the answer when the next limit passes.
    /// It changes state, so views never call it.
    private func refreshJournalSafetyTimers() {
        let now = clock.now()
        updateJournalWriterSafetyHold {
            $0.observe(isWritable: canMutateJournal, isLoading: isLoadingJournal, now: now)
        }
        let writerAvailable = canMutateJournal || isJournalWriterSettling(now: now)
        if isJournalSafetyConnecting(writerAvailable: writerAvailable) {
            if journalSafetyConnectingSince == nil {
                journalSafetyConnectingSince = now
            }
        } else if journalSafetyConnectingSince != nil {
            journalSafetyConnectingSince = nil
        }
        let isUploadPending = !isNetworkOffline
            && (journalICloudUploadScan?.pendingFileCount ?? 0) > 0
        if isUploadPending {
            if journalSafetyUploadPendingSince == nil {
                journalSafetyUploadPendingSince = now
            }
        } else if journalSafetyUploadPendingSince != nil {
            journalSafetyUploadPendingSince = nil
        }
        scheduleJournalSafetyClockWake()
    }

    private func scheduleJournalSafetyClockWake() {
        let now = clock.now()
        var deadlines = journalWriterSafetyHold.deadlines
        if let since = journalSafetyConnectingSince {
            deadlines.append(since.addingTimeInterval(Self.journalSafetyConnectingStallSeconds))
        }
        if let deadline = journalUploadStallDeadline {
            deadlines.append(deadline)
        }
        for draft in firstInstallDrafts {
            deadlines.append(
                draft.updatedAt.addingTimeInterval(Self.journalDraftFirstCopyGraceSeconds)
            )
        }
        journalSafetyClockTask?.cancel()
        journalSafetyClockTask = nil
        guard let next = deadlines.filter({ $0 > now }).min() else { return }
        let delay = UInt64((next.timeIntervalSince(now) + 0.1) * 1_000_000_000)
        let scheduler = scheduler
        journalSafetyClockTask = Task { @MainActor [weak self] in
            try? await scheduler.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            self.journalSafetyClockTask = nil
            if self.journalSafetyClockGeneration < UInt64.max {
                self.journalSafetyClockGeneration += 1
            }
            self.refreshJournalSafetyTimers()
        }
    }

    /// Local commits change files the latest scan has not seen. Re-check them
    /// on a short backoff instead of waiting for the next monitor tick, and
    /// stop once a newer scan finds nothing left to upload.
    private func noteJournalLocalWrite() {
        let writtenAt = clock.now()
        journalLastLocalWriteAt = writtenAt
        journalSafetyRescanTask?.cancel()
        guard journalUsesICloud,
              JournalStore.isAppICloudContainerRoot(store.rootURL) else { return }
        let scheduler = scheduler
        journalSafetyRescanTask = Task { @MainActor [weak self] in
            for delay: UInt64 in [1, 2, 4, 8, 16] {
                try? await scheduler.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.refreshJournalSafetyScan()
                if let scan = self.journalICloudUploadScan,
                   scan.scannedAt >= writtenAt,
                   scan.pendingFileCount == 0 {
                    return
                }
            }
        }
    }

    private func noteJournalEntriesWrittenLocally(_ storageIDs: [String]) {
        guard !storageIDs.isEmpty else { return }
        let writtenAt = clock.now()
        for storageID in storageIDs {
            journalEntriesWrittenSinceScan[storageID] = writtenAt
        }
    }

    private func refreshICloudAccountAvailability() {
        let isAvailable = FileManager.default.ubiquityIdentityToken != nil
        if hasICloudAccount != isAvailable {
            hasICloudAccount = isAvailable
        }
    }

    /// Signing out, turning iCloud Drive off and losing the network must all
    /// change the answer while the app stays open.
    private func startJournalSafetyObservers() {
        if journalNetworkPathMonitor == nil {
            journalNetworkPathMonitor = JournalNetworkPathMonitor { [weak self] isOffline in
                guard let self, self.isNetworkOffline != isOffline else { return }
                self.isNetworkOffline = isOffline
                self.refreshJournalSafetyTimers()
            }
        }
        if ubiquityIdentityObserver == nil {
            ubiquityIdentityObserver = NotificationCenter.default.addObserver(
                forName: .NSUbiquityIdentityDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshICloudAccountAvailability()
                }
            }
        }
    }

    /// Re-reads iCloud upload state for every journal file, off the main actor.
    /// Row badges show nothing until a scan exists, and the monitor's first
    /// pass usually runs before the iCloud folder is attached; scan as soon
    /// as entries start arriving instead of 15 s later.
    private func scheduleInitialJournalSafetyScanIfNeeded() {
        guard journalICloudUploadScan == nil,
              !isInitialJournalSafetyScanScheduled else { return }
        isInitialJournalSafetyScanScheduled = true
        Task { @MainActor [weak self] in
            await self?.refreshJournalSafetyScan()
            self?.isInitialJournalSafetyScanScheduled = false
        }
    }

    func refreshJournalSafetyScan() async {
        let root = store.rootURL
        guard journalUsesICloud,
              JournalStore.isAppICloudContainerRoot(root) else {
            journalICloudUploadScan = nil
            if !journalEntriesWrittenSinceScan.isEmpty {
                journalEntriesWrittenSinceScan = [:]
            }
            return
        }
        let startedAt = clock.now()
        let scan = await Task.detached(priority: .utility) {
            JournalICloudUploadScanner.scan(root: root, now: startedAt)
        }.value
        guard store.rootURL == root else { return }
        // Writes from before this scan started are now accounted for; a scan
        // with unchanged facts still replaces an older one those writes made
        // stale.
        if journalEntriesWrittenSinceScan.values.contains(where: { $0 <= startedAt }) {
            journalEntriesWrittenSinceScan = journalEntriesWrittenSinceScan.filter {
                $0.value > startedAt
            }
        }
        if !scan.hasSameUploadState(as: journalICloudUploadScan)
            || hasUnscannedJournalWrites {
            journalICloudUploadScan = scan
            writerTrace("scan entries=\(scan.pendingEntryCount) files=\(scan.pendingFileCount) shared=\(scan.pendingSharedFileNames.joined(separator: ",")) errors=\(scan.uploadErrorsByEntryStorageID.count)")
        }
        // Recovery copies and committed drafts are released only on iCloud's
        // own upload report, which can arrive long after the write.
        await refreshFirstInstallDraftCloudUploadState()
        if firstInstallDrafts.contains(where: { $0.canonicalCommit != nil }) {
            scheduleFirstInstallDraftPromotionIfNeeded()
        }
        refreshJournalSafetyTimers()
        if JournalSafetyEvaluator.evaluate(journalSafetyInputs).level == .protected {
            journalLastConfirmedProtectedAt = scan.scannedAt
            preferences.setLastConfirmedProtectedAt(scan.scannedAt)
        }
    }

    /// Keeps the safety answer fresh while the app is in front: quickly while
    /// anything is in flight, slowly once everything is in iCloud.
    func startJournalSafetyMonitoring() {
        startJournalSafetyObservers()
        refreshICloudAccountAvailability()
        refreshJournalSafetyTimers()
        writerTrace("monitor start (launch or foreground) canMutate=\(canMutateJournal)")
        guard journalSafetyMonitorTask == nil else { return }
        if Self.writerTraceEnabled {
            Task { @MainActor [weak self] in
                var last: Bool?
                while !Task.isCancelled {
                    guard let self else { return }
                    if last != self.canMutateJournal {
                        last = self.canMutateJournal
                        self.writerTrace("canMutateJournal = \(self.canMutateJournal) diag=\(self.writerUnavailableDiagnostic)")
                    }
                    try? await self.scheduler.sleep(nanoseconds: 250_000_000)
                }
            }
        }
        journalSafetyMonitorTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                // Journals and queued journal choices are one small file;
                // keep them moving even while entries are still arriving.
                await self.reloadJournalLibraryIfChanged()
                await self.flushPendingJournalAssignmentsIfPossible()
                self.refreshICloudAccountAvailability()
                // Never compete with the journal loading in: the upload scan
                // walks every entry file and queries the iCloud daemon. The
                // first scan is the exception, since every row badge waits
                // for it.
                if !self.isLoadingJournal {
                    await self.reloadEntriesIfChangedOnOtherDevices()
                    await self.refreshJournalSafetyScan()
                } else if self.journalICloudUploadScan == nil {
                    await self.refreshJournalSafetyScan()
                }
                self.nudgeProductionWritingPreparationIfStalled()
                await self.applyQueuedMediaRemovals()
                if let last = self.writerDiagnosticsLastPublishedAt,
                   self.clock.now().timeIntervalSince(last) < 30 {
                    // Published recently.
                } else {
                    self.publishWriterDiagnostics()
                }
                self.refreshJournalSafetyTimers()
                // Syncing is the state people watch; poll it fast so green
                // arrives soon after the last file uploads.
                let interval: UInt64 = switch self.journalSafetyStatus.level {
                case .protected: 60_000_000_000
                case .syncing: 5_000_000_000
                default: 15_000_000_000
                }
                try? await self.scheduler.sleep(nanoseconds: interval)
            }
        }
    }

    /// Stops watching iCloud while in background; see
    /// `ICloudEntryHydrationCoordinator.setSuspended`.
    func setICloudWatchingSuspended(_ suspended: Bool) {
        isICloudWatchingSuspended = suspended
        iCloudEntryHydrationCoordinator?.setSuspended(suspended)
    }

    func stopJournalSafetyMonitoring() {
        journalSafetyMonitorTask?.cancel()
        journalSafetyMonitorTask = nil
    }

    /// The status page's Try Again: reconnect iCloud, re-check writing access,
    /// then re-scan uploads. It is not "connecting": the page keeps its
    /// answer and shows the button as "Checking…" while this runs.
    func retryJournalSafety() async {
        guard !isRetryingJournalSafety else { return }
        isRetryingJournalSafety = true
        defer { isRetryingJournalSafety = false }
        refreshICloudAccountAvailability()
        _ = await retryICloudJournalRootIfNeeded(reason: "journal-safety-retry")
        await ensureProductionWritingReady()
        // Push waiting entries now: publish recovery copies and promote
        // drafts and paused edits into the iCloud journal.
        attemptedDraftRecoveryCheckpointPromotions.removeAll()
        scheduleFirstInstallDraftCloudReconciliation()
        scheduleFirstInstallDraftPromotionIfNeeded()
        await refreshJournalSafetyScan()
        // The person asked: answer now rather than after a preparation hold,
        // and measure any further connecting from this attempt.
        updateJournalWriterSafetyHold { $0.endPreparationHold() }
        journalSafetyConnectingSince = nil
        refreshJournalSafetyTimers()
    }

    #if UI_TEST_SUPPORT
    private var uiTestForcedJournalSafetyStatus: JournalSafetyStatus? {
        guard Self.usesUITestLocalJournalRoot,
              let raw = ProcessInfo.processInfo.environment[
                  "LOCALJOURNAL_UI_TEST_JOURNAL_SAFETY"
              ]
        else { return nil }
        let confirmed = clock.now().addingTimeInterval(-120)
        switch raw {
        case "protected":
            return JournalSafetyStatus(level: .protected, reason: .allUploaded, lastConfirmedProtectedAt: confirmed)
        case "syncing":
            return JournalSafetyStatus(level: .syncing, reason: .uploading(pendingEntryCount: 3), lastConfirmedProtectedAt: confirmed)
        case "uploadFailed":
            return JournalSafetyStatus(level: .localOnly, reason: .uploadFailed(message: "iCloud storage is full."), lastConfirmedProtectedAt: confirmed)
        default:
            return nil
        }
    }
    #endif

    #if os(iOS)
    @discardableResult
    private func performICloudJournalSyncAttempt(reason: String) async -> Bool {
        let rootGenerationBeforeAttempt = rootCoordinator.snapshot().rootGeneration
        guard await retryICloudJournalRootIfNeeded(reason: reason) else {
            return false
        }
        return await finishICloudJournalSyncAttempt(
            rootGenerationBeforeAttempt: rootGenerationBeforeAttempt
        )
    }

    @discardableResult
    private func performICloudJournalSyncAttempt(
        resolvedRoot: URL
    ) async -> Bool {
        let rootGenerationBeforeAttempt = rootCoordinator.snapshot().rootGeneration
        guard await transitionToResolvedAppICloudRoot(resolvedRoot) else {
            return false
        }
        return await finishICloudJournalSyncAttempt(
            rootGenerationBeforeAttempt: rootGenerationBeforeAttempt
        )
    }

    private func finishICloudJournalSyncAttempt(
        rootGenerationBeforeAttempt: UInt64
    ) async -> Bool {
        let rootSnapshotAfterAttempt = rootCoordinator.snapshot()
        let transitionLoadedSnapshot = rootSnapshotAfterAttempt.currentSession != nil
            && rootSnapshotAfterAttempt.rootGeneration != rootGenerationBeforeAttempt
        let isICloudRoot = JournalStore.isAppICloudContainerRoot(store.rootURL)
        if isICloudRoot {
            if let session = rootSnapshotAfterAttempt.currentSession,
               iCloudEntryHydrationCoordinator == nil {
                startICloudEntryStreamingIfNeeded(session: session)
            }
            requestUbiquitousJournalMetadataDownloadInBackground()
            iCloudEntryHydrationCoordinator?.rescan()
            if entries.isEmpty && trashEntries.isEmpty {
                startInitialICloudEntryLoadIfNeeded(reason: "iCloud resume")
            }
        }
        if !transitionLoadedSnapshot, !isICloudRoot {
            await reloadAll()
        }
        verifyJournalFolder()
        scheduleProductionWritingPreparation()
        return true
    }

    private func transitionToResolvedAppICloudRoot(_ appICloudRoot: URL) async -> Bool {
        if rootCoordinator.snapshot().currentSession != nil,
           JournalStore.canonicalRootIdentity(for: store.rootURL)
            == JournalStore.canonicalRootIdentity(for: appICloudRoot) {
            return true
        }
        let transitioned = await transitionJournalRoot(
            to: appICloudRoot,
            bookmarkData: nil,
            defaultsIntent: .appDefault,
            allowsMissingManagedRoot: true,
            successStatus: "Using Daypost iCloud container"
        )
        if transitioned {
            lastICloudRootTransitionError = nil
        } else {
            lastICloudRootTransitionError = statusMessage
            entryLoadError = statusMessage
            journalFolderHealth = .failed(statusMessage, clock.now())
        }
        return transitioned
    }

    private static func resolveAppICloudRootURLOffMain(timeoutSeconds: UInt64) async -> URL? {
        await NonBlockingTimeout.value(
            timeoutSeconds: TimeInterval(timeoutSeconds),
            operation: { JournalStore.appICloudRootURL() }
        )
    }

    /// Resolves off the main actor without discarding a result that arrives
    /// after the interactive startup budget. This lane is intentionally owned
    /// by the model so a slow first File Provider attachment can complete the
    /// current launch instead of merely making the second launch work.
    private static func resolveAppICloudRootURLRetainingLateResult() async -> URL? {
        await RetainedBackgroundResolver.value {
            JournalStore.appICloudRootURL()
        }
    }

    private func scheduleICloudContainerAttachmentIfNeeded() {
        guard !usesUITestFirstInstallOfflineFixture,
              !isFreeProvisioningBuild,
              isOfficialICloudJournalUnavailable,
              iCloudContainerResolutionTask == nil,
              iCloudContainerResolutionGeneration < UInt64.max,
              let expectedRootSession = rootCoordinator.snapshot().currentSession
        else { return }
        let expectedRepositoryRootID = journalRepositoryRootID
        let expectedRootURL = store.rootURL.standardizedFileURL
        iCloudContainerResolutionGeneration += 1
        let generation = iCloudContainerResolutionGeneration
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(
            .cloudContainerResolutionStarted
        )
        // One retained resolver represents the system's File Provider mount.
        // It suspends off the main actor and preserves a late result, so the UI
        // does not need a retry loop or a user-facing Retry button.
        iCloudContainerResolutionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let resolvedRoot = await Self
                .resolveAppICloudRootURLRetainingLateResult() else {
                guard self.iCloudContainerResolutionGeneration == generation else {
                    return
                }
                self.iCloudContainerResolutionTask = nil
                self.scheduleICloudContainerAttachmentRetry()
                return
            }
            guard !Task.isCancelled,
                  self.iCloudContainerResolutionGeneration == generation,
                  !self.usesUITestFirstInstallOfflineFixture,
                  self.rootCoordinator.isCurrent(expectedRootSession),
                  self.journalRepositoryRootID == expectedRepositoryRootID,
                  self.store.rootURL.standardizedFileURL == expectedRootURL,
                  self.isOfficialICloudJournalUnavailable else {
                if self.iCloudContainerResolutionGeneration == generation {
                    self.iCloudContainerResolutionTask = nil
                }
                return
            }
            InstalledLaunchPerformanceProbe.shared.markStartupPhase(
                .cloudContainerResolved
            )
            let attached = await self.performICloudJournalSyncAttempt(
                resolvedRoot: resolvedRoot
            )
            guard self.iCloudContainerResolutionGeneration == generation else {
                return
            }
            self.iCloudContainerResolutionTask = nil
            if !attached {
                self.scheduleICloudContainerAttachmentRetry()
            }
        }
    }

    /// No URL yet, an unsaved editor draft, another transition or a drain
    /// timeout ended the attempt, and only a return to the foreground armed
    /// it again; old entries never loaded while the app stayed open. Retry
    /// on a bounded backoff instead.
    private func scheduleICloudContainerAttachmentRetry() {
        iCloudContainerAttachRetryTask?.cancel()
        iCloudContainerAttachRetryTask = nil
        let delays: [UInt64] = [1, 2, 4, 8, 15, 30, 60]
        let attempt = iCloudContainerAttachRetryAttempt
        guard attempt < delays.count else { return }
        iCloudContainerAttachRetryAttempt = attempt + 1
        iCloudContainerAttachRetryTask = Task { @MainActor [weak self] in
            try? await self?.scheduler.sleep(
                nanoseconds: delays[attempt] * 1_000_000_000
            )
            guard !Task.isCancelled, let self else { return }
            self.iCloudContainerAttachRetryTask = nil
            self.scheduleICloudContainerAttachmentIfNeeded()
        }
    }

    #endif

    private func resetICloudContainerResolutionState() {
        iCloudContainerResolutionTask?.cancel()
        iCloudContainerResolutionTask = nil
        iCloudContainerAttachRetryTask?.cancel()
        iCloudContainerAttachRetryTask = nil
        if iCloudContainerResolutionGeneration < UInt64.max {
            iCloudContainerResolutionGeneration += 1
        }
    }

    private func markICloudJournalUnavailable() async {
        #if os(iOS)
        await closeJournalSession(reason: .rootDisconnected)
        if await loadImmediateStartupProjectionIfAvailable() {
            presentCachedICloudConnectingState()
        } else {
            presentEmptyICloudConnectingState()
        }
        #endif
    }

    #if os(iOS)
    private func presentCachedICloudConnectingState() {
        entryLoadError = isShowingLegacyStartupProjection
            ? "Showing your last local journal index while iCloud restores media and live state."
            : "iCloud Drive is still connecting. Showing the last synced copy."
        journalFolderHealth = .readOnly(
            entryLoadError ?? "Connecting to iCloud Drive",
            clock.now()
        )
        statusMessage = "Showing last synced journal while iCloud connects"
    }

    private func presentEmptyICloudConnectingState() {
        entryLoadError = "Connecting to iCloud Drive. Your journal will appear automatically."
        journalFolderHealth = .checking
        statusMessage = "Connecting to iCloud Drive"
    }

    private func loadImmediateStartupProjectionIfAvailable() async -> Bool {
        if await loadCachedStartupSnapshotIfAvailable() {
            return true
        }
        if await loadAutomaticBackupStartupProjectionIfAvailable() {
            return true
        }
        return await loadLegacySearchStartupProjectionIfAvailable()
    }

    private func loadAutomaticBackupStartupProjectionIfAvailable() async -> Bool {
        guard !isFreeProvisioningBuild,
              !Self.usesUITestLocalJournalRoot,
              preferences.journalRootWasConfirmedByApp,
              let configuredRoot = preferences.configuredJournalRoot()?.url,
              JournalStore.isAppICloudContainerRoot(configuredRoot),
              let backupRoot = try? Self.prepareAutomaticBackupRootURL()
        else { return false }
        let currentFingerprint = Self.currentICloudIdentityFingerprint()
        let lastVerifiedFingerprint = preferences.lastVerifiedICloudIdentityFingerprint
        // The backup is keyed by the root directory, which normally changes
        // with the account. Never rely on that alone after a definite switch:
        // the next step would seed the new account's cache with this backup.
        if let currentFingerprint,
           let lastVerifiedFingerprint,
           currentFingerprint != lastVerifiedFingerprint {
            return false
        }

        let snapshot = await Task.detached(priority: .userInitiated) {
            try? JournalAutomaticBackupStartupProjection.load(
                automaticBackupRootURL: backupRoot,
                journalRootURL: configuredRoot
            )
        }.value
        guard let snapshot else { return false }
        versionedState = VersionedJournalState(snapshot: snapshot)
        journalStateICloudIdentityFingerprint = JournalICloudIdentityBinding
            .startupIdentity(
                current: currentFingerprint,
                lastVerified: lastVerifiedFingerprint
            )
        applyReloadedCollections(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            )
        )
        isShowingCachedStartupSnapshot = true
        isShowingLegacyStartupProjection = false

        // Once the exact current root identity has selected a verified backup,
        // seed the compact account-keyed cache for still faster later launches.
        if let identityFingerprint = currentFingerprint {
            let cache = startupSnapshotCache
            Task.detached(priority: .utility) {
                try? cache.save(
                    snapshot: snapshot,
                    containerIdentifier: JournalStore.iCloudContainerIdentifier,
                    identityFingerprint: identityFingerprint
                )
            }
        }
        return true
    }

    /// Build 53 already persisted complete entry text in SearchCache but did
    /// not yet write the account-bound startup snapshot. This read-only bridge
    /// prevents an upgrade from paying one final 30-second blank launch. It is
    /// used only for a previously confirmed production iCloud root; the live
    /// account-verified snapshot replaces it wholesale.
    private func loadLegacySearchStartupProjectionIfAvailable() async -> Bool {
        guard !isFreeProvisioningBuild,
              !Self.usesUITestLocalJournalRoot,
              preferences.journalRootWasConfirmedByApp,
              let configuredRoot = preferences.configuredJournalRoot()?.url,
              JournalStore.isAppICloudContainerRoot(configuredRoot),
              let searchCache,
              // The index is shared by every account this device has used:
              // paint it only for the exact account it was written for.
              let identityFingerprint = JournalICloudIdentityBinding.startupIdentity(
                current: Self.currentICloudIdentityFingerprint(),
                lastVerified: preferences.lastVerifiedICloudIdentityFingerprint
              )
        else { return false }
        let owner = JournalICloudIdentityBinding.searchCacheOwner(
            isICloudContainerRoot: true,
            rootPath: configuredRoot.standardizedFileURL.path,
            identityFingerprint: identityFingerprint
        )
        let projection = await Task.detached(priority: .userInitiated) {
            try? searchCache.startupProjection(owner: owner)
        }.value
        guard let projection, !projection.isEmpty else { return false }
        versionedState = VersionedJournalState()
        journalStateICloudIdentityFingerprint = identityFingerprint
        applyReloadedCollections(
            EntryCollections(active: projection, trash: [])
        )
        isShowingCachedStartupSnapshot = true
        isShowingLegacyStartupProjection = true
        return true
    }
    #endif

    /// Streaming is the only iPhone load path, so it must also refresh the
    /// startup snapshot; otherwise the next launch has nothing to paint and
    /// old entries trickle in last.
    private func finishStreamingHydration(session: JournalRootSessionIdentity) {
        guard rootCoordinator.isCurrent(session),
              JournalStore.isAppICloudContainerRoot(store.rootURL)
        else { return }
        isShowingCachedStartupSnapshot = false
        isShowingLegacyStartupProjection = false
        persistStreamedStartupSnapshotIfChanged(
            session: session,
            requireCompleteHydration: true
        )
        scheduleMissingEntryRecoveryImportIfNeeded()
    }

    /// Saves the streamed journal for the next launch, at most once per change.
    /// Hydration completion saves the whole journal; going to the background
    /// (`requireCompleteHydration: false`) also saves a partial one, because
    /// painting the newest entries at once beats an empty list.
    func persistStreamedStartupSnapshotIfChanged(
        session: JournalRootSessionIdentity? = nil,
        requireCompleteHydration: Bool = false
    ) {
        // Complete means every listed pair is shown or confirmed absent. A
        // pair that is present but unreadable (still downloading) keeps the
        // journal partial for publishing purposes.
        let isComplete = iCloudTextHydrationTotal > 0
            && iCloudTextHydrationCompleted + iCloudTextHydrationMissing
                >= iCloudTextHydrationTotal
        let state = streamedStateForPersistence()
        guard let session = session ?? rootCoordinator.snapshot().currentSession,
              isComplete || (!requireCompleteHydration
                  && !(state.active.isEmpty
                      && state.trash.isEmpty)),
              lastPersistedStreamedStartupState != state
        else { return }
        lastPersistedStreamedStartupState = state
        // A partial journal is fine for this device's next paint, but the
        // shared timeline catalog paints other devices' first launch: a
        // partial one there would make old entries look deleted.
        persistStartupSnapshotIfEligible(
            state: state,
            session: session,
            publishesTimelineCatalog: isComplete
        )
    }

    private func persistStartupSnapshotIfEligible(
        state: VersionedJournalState,
        session: JournalRootSessionIdentity,
        publishesTimelineCatalog: Bool = true
    ) {
        guard rootCoordinator.isCurrent(session),
              JournalStore.isAppICloudContainerRoot(store.rootURL),
              let identityFingerprint = Self.currentICloudIdentityFingerprint(),
              // Saving another account's rows under this fingerprint would
              // paint them for this account on every later launch.
              JournalICloudIdentityBinding.stateMayFollow(
                bound: journalStateICloudIdentityFingerprint,
                current: identityFingerprint
              )
        else { return }
        preferences.setLastVerifiedICloudIdentityFingerprint(identityFingerprint)
        let snapshot = JournalSnapshot(
            active: state.active,
            trash: state.trash,
            issues: state.issues
        )
        let cache = startupSnapshotCache
        Task.detached(priority: .utility) {
            try? cache.save(
                snapshot: snapshot,
                containerIdentifier: JournalStore.iCloudContainerIdentifier,
                identityFingerprint: identityFingerprint
            )
        }
        if publishesTimelineCatalog {
            scheduleTimelineCatalogPublication()
        }
    }

    #if os(iOS)
    private func loadCachedStartupSnapshotIfAvailable() async -> Bool {
        guard !isFreeProvisioningBuild,
              !Self.usesUITestLocalJournalRoot
        else { return false }
        let currentFingerprint = Self.currentICloudIdentityFingerprint()
        let storedFingerprint = preferences.lastVerifiedICloudIdentityFingerprint
        if let currentFingerprint,
           let storedFingerprint,
           currentFingerprint != storedFingerprint {
            // A definite Apple ID change must never display the previous
            // account's startup snapshot. A temporarily unavailable token is
            // different: retain offline read access to this device's last
            // verified snapshot until live iCloud can be checked again.
            return false
        }
        guard let identityFingerprint = currentFingerprint ?? storedFingerprint
        else { return false }
        let cache = startupSnapshotCache
        let snapshot = await Task.detached(priority: .userInitiated) {
            try? cache.load(
                containerIdentifier: JournalStore.iCloudContainerIdentifier,
                identityFingerprint: identityFingerprint
            )
        }.value
        guard let snapshot else { return false }
        versionedState = VersionedJournalState(snapshot: snapshot)
        journalStateICloudIdentityFingerprint = identityFingerprint
        applyReloadedCollections(
            EntryCollections(
                active: versionedState.activeEntries,
                trash: versionedState.trashEntries
            )
        )
        isShowingCachedStartupSnapshot = true
        isShowingLegacyStartupProjection = false
        return true
    }
    #endif

    /// False once the signed-in Apple Account is not provably the one the
    /// in-memory journal was loaded under. Such state must not be cached on
    /// this device or published into the signed-in account's journal.
    private var journalStateMatchesSignedInICloudAccount: Bool {
        JournalICloudIdentityBinding.stateMayFollow(
            bound: journalStateICloudIdentityFingerprint,
            current: Self.currentICloudIdentityFingerprint()
        )
    }

    /// The owner of search-index rows written from the current journal
    /// state, or nil while that state is not provably the signed-in
    /// account's (the account-change check reopens the journal first).
    private var currentSearchCacheOwner: String? {
        let rootURL = store.rootURL
        let rootPath = rootURL.standardizedFileURL.path
        guard JournalStore.isAppICloudContainerRoot(rootURL) else {
            return JournalICloudIdentityBinding.searchCacheOwner(
                isICloudContainerRoot: false,
                rootPath: rootPath,
                identityFingerprint: nil
            )
        }
        let current = Self.currentICloudIdentityFingerprint()
        guard JournalICloudIdentityBinding.stateMayFollow(
            bound: journalStateICloudIdentityFingerprint,
            current: current
        ) else { return nil }
        return JournalICloudIdentityBinding.searchCacheOwner(
            isICloudContainerRoot: true,
            rootPath: rootPath,
            identityFingerprint: current
        )
    }

    nonisolated private static func currentICloudIdentityFingerprint(
        fileManager: FileManager = .default
    ) -> String? {
        guard let token = fileManager.ubiquityIdentityToken,
              let data = try? NSKeyedArchiver.archivedData(
                withRootObject: token,
                requiringSecureCoding: false
              ) else {
            return nil
        }
        return SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func verifyJournalFolder() {
        if let reason = repositoryWriterAvailability.unavailableReason {
            journalFolderHealth = .readOnly(reason, clock.now())
            return
        }
        #if os(iOS)
        if JournalStore.isAppICloudContainerRoot(store.rootURL), entries.isEmpty, trashEntries.isEmpty {
            journalFolderHealth = .checking
            if !statusMessage.localizedCaseInsensitiveContains("syncing journal") {
                statusMessage = "Syncing journal from iCloud..."
            }
            return
        }
        #endif
        journalFolderHealth = .checking
        do {
            try Self.verifyWritableStore(store)
            journalFolderHealth = .writable(clock.now())
            if statusMessage.localizedCaseInsensitiveContains("timed out") {
                statusMessage = entries.isEmpty ? "Ready" : "Loaded \(entries.count) entries"
            }
        } catch {
            journalFolderHealth = .failed(error.userSafeDescription, clock.now())
        }
    }

    func setExternalRoot(_ url: URL) {
        externalRootPath = url.path
        preferences.setExternalMediaRootPath(url.path)
    }

    func setExternalBackupRoot(_ url: URL) async {
        #if os(iOS)
        statusMessage = "External journal backup is available in the Mac app."
        return
        #else
        guard !isBackingUpJournal else { return }
        externalBackupStatusMessage = "Checking backup folder access..."
        do {
            let bookmark = try preferences.makeExternalBackupRootBookmark(for: url)
            let configured = try preferences.resolveExternalBackupRootBookmark(
                bookmark
            )
            let newLease = try AppJournalRootLease(
                url: configured.url,
                requiresSecurityScope: true
            )
            var committed = false
            defer {
                if !committed {
                    newLease.release()
                }
            }

            preferences.applyExternalBackupRoot(
                url: configured.url,
                bookmarkData: bookmark
            )
            let previousLease = externalBackupRootLease
            externalBackupRootURL = configured.url
            externalBackupRootLease = newLease
            externalBackupPath = configured.url.path
            committed = true
            previousLease?.release()

            externalBackupStatusMessage = "Optional backup folder is ready."
            statusMessage = "Backup folder access is ready"
        } catch {
            let message = error.userSafeDescription
            externalBackupStatusMessage = "Could not use this backup folder: \(message)"
            statusMessage = message
        }
        #endif
    }

    /// Notices an Apple Account switch in a live process. The container path
    /// is the same for every account and the root directory is not always
    /// recreated, so without this the previous account's rows stay on screen,
    /// mix into the new account's stream and get saved and published under
    /// it. Runs on NSUbiquityIdentityDidChange and on every foreground, since
    /// a suspended app can miss the notification.
    func reconcileICloudIdentityIfChanged() async {
        guard JournalStore.isAppICloudContainerRoot(store.rootURL),
              rootCoordinator.snapshot().currentSession != nil,
              JournalICloudIdentityBinding.hasDefinitelyChanged(
                bound: journalStateICloudIdentityFingerprint,
                current: Self.currentICloudIdentityFingerprint()
              )
        else { return }
        // Reopening would discard the editor's unsaved text, which cannot
        // move into the new account's journal either; saves stay paused and
        // the next foreground or account notice tries again.
        guard !hasUnsavedEditorDraft || isEditingFirstInstallDraft else {
            statusMessage = "Your Apple Account changed. Saving is paused."
            return
        }
        traceStartup("iCloud account changed; reopening the journal")
        // Reopening prepares fresh state for the signed-in account and the
        // attach refuses to retain rows bound to the previous one.
        let rootURL = store.rootURL
        let reopened = await transitionJournalRoot(
            to: rootURL,
            bookmarkData: nil,
            defaultsIntent: .preserve,
            allowsMissingManagedRoot: Self.allowsMissingManagedJournalRoot(rootURL),
            successStatus: "Journal reopened for this Apple Account"
        )
        if reopened {
            scheduleProductionWritingPreparation()
        } else {
            // Never leave the previous account's entries on screen.
            await closeJournalSession(reason: .rootDisconnected)
        }
    }

    private func rebindManagedICloudRootIfNeeded(
        reason: String
    ) async -> ManagedICloudRootRebindOutcome {
        guard JournalStore.isAppICloudContainerRoot(store.rootURL),
              let expectedRootID = journalRepositoryRootID else {
            return .unchanged
        }
        let observedRootID: JournalRootID
        do {
            observedRootID = try JournalRootID.descriptorAnchored(
                at: store.rootURL
            )
        } catch {
            statusMessage = "The iCloud journal folder is temporarily unavailable. Try again after iCloud Drive finishes preparing it."
            return .failed
        }
        guard observedRootID != expectedRootID else {
            return .unchanged
        }

        let rootURL = store.rootURL
        let rebound = await transitionJournalRoot(
            to: rootURL,
            bookmarkData: nil,
            defaultsIntent: .preserve,
            allowsMissingManagedRoot: false,
            successStatus: "Reopened the rematerialized iCloud journal (\(reason))"
        )
        guard rebound else { return .failed }
        return .rebound
    }

    private func automaticRegistrationReplacement(
        for access: JournalProductionAccessSnapshot,
        installIdentity: JournalAppInstallIdentity
    ) -> Bool? {
        guard case .available(let registry) = access.registry.status else {
            return nil
        }
        let existing = registry.registrations.first {
            $0.deviceIdentityDigest == installIdentity.deviceIdentityDigest
        }
        // A first registration only announces this installation, so it may
        // run even when the rest of the journal could not be inspected (an
        // unreadable branch history must not keep a device unregistered).
        // Replacing one changes an acknowledgement that other devices'
        // approvals embed; that waits for a complete inspection.
        guard let existing else { return false }
        guard access.scanGeneration != nil else { return nil }
        if existing.protocolVersion < .branchSnapshotV4 {
            return true
        }
        if access.blockers.contains(.currentDeviceRegistrationRequired) {
            return true
        }
        // Once the mutable registration already describes this build and
        // descriptor root, `acknowledgementChanged` means the active immutable
        // approval still embeds the previous acknowledgement. Re-registering
        // cannot change that event and only creates a loop; the next state-
        // machine step must issue a new approval that embeds the current ack.
        return nil
    }

    private func ensureVerifiedAutomaticBackup(
        for access: JournalProductionAccessSnapshot,
        controller: JournalProductionAccessController,
        provider: JournalVerifiedProductionBackupProvider
    ) async throws -> Bool {
        guard let scanGeneration = access.scanGeneration else { return false }
        writerTrace("automatic backup begin")
        defer { writerTrace("automatic backup end") }
        let requirement = JournalProductionBackupRequirement(
            rootID: controller.rootID,
            scanGeneration: scanGeneration
        )

        // A newly signed-in iCloud device often materializes the journal in
        // waves: the branch/control plane arrives first, followed by indexes,
        // canonical entry pairs, and diagnostic archives. A backup started in
        // the middle of that expansion correctly fails with `sourceChanged`
        // (or `sourceNotDownloaded`). Treat those as download progress, ask
        // File Provider for the namespace again, and retry the same exact
        // production requirement. Other backup failures remain fail-closed.
        let retryDelays: [UInt64] = [1, 2, 3, 5, 8, 13, 21]
        for attempt in 0...retryDelays.count {
            guard !Task.isCancelled else { return false }
            if case .ready = await provider.readiness(for: requirement) {
                return true
            }
            do {
                try await createProductionBackupPausingDraftPublishing(
                    provider: provider,
                    requirement: requirement
                )
                guard case .ready = await provider.readiness(for: requirement)
                else {
                    throw JournalBackupError.verificationFailed
                }
                return true
            } catch let error as JournalBackupError {
                let waitsForICloud: Bool
                switch error {
                case .sourceChanged, .sourceNotDownloaded, .sourceUnavailable,
                     .operationOutcomePending:
                    waitsForICloud = true
                default:
                    waitsForICloud = false
                }
                guard waitsForICloud, attempt < retryDelays.count else {
                    throw error
                }
                if error == .sourceNotDownloaded {
                    await requestProductionBackupSourceMaterialization()
                } else {
                    _ = await requestProductionICloudMaterialization()
                }
                try? await scheduler.sleep(
                    nanoseconds: retryDelays[attempt] * 1_000_000_000
                )
                guard !Task.isCancelled else { return false }
            }
        }
        return false
    }

    private func automaticallyArchiveCanonicalDiagnostics(
        for access: JournalProductionAccessSnapshot,
        controller: JournalProductionAccessController,
        provider: JournalVerifiedProductionBackupProvider
    ) async throws -> Bool {
        guard access.blockers.contains(.canonicalDiagnostics),
              try await ensureVerifiedAutomaticBackup(
                for: access,
                controller: controller,
                provider: provider
              ) else {
            return false
        }
        let inbox = try await controller.canonicalDiagnosticInbox()
        guard inbox.coverageComplete,
              let generation = inbox.scanGeneration,
              generation == access.scanGeneration,
              !inbox.artifacts.isEmpty,
              inbox.artifacts.allSatisfy({ $0.state == .ready }) else {
            return false
        }
        let selections = inbox.artifacts.map {
            JournalCanonicalDiagnosticRemediationSelection(
                artifactID: $0.id,
                scanGeneration: generation
            )
        }
        switch await controller.archiveCanonicalDiagnostics(selections) {
        case .archived(let count):
            return count == selections.count
        case .alreadyArchived, .staleSelection, .outcomePending:
            // A stale or pending result is safe to inspect again. Core either
            // made no change or owns the exact durable recovery decision.
            return true
        case .blocked:
            return false
        }
    }

    private func automaticallyRemediateConflictCopies(
        for access: JournalProductionAccessSnapshot,
        controller: JournalProductionAccessController,
        provider: JournalVerifiedProductionBackupProvider
    ) async throws -> Bool {
        guard access.phase == .conflictRemediation,
              try await ensureVerifiedAutomaticBackup(
                for: access,
                controller: controller,
                provider: provider
              ) else {
            return false
        }
        let inbox = try JournalConflictInboxScanner(rootURL: store.rootURL).scan()
        guard inbox.coverage.isComplete,
              inbox.issues.isEmpty,
              !inbox.artifacts.isEmpty else {
            return false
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
            switch await controller.archiveConflictDiagnostics(
                diagnosticSelections
            ) {
            case .archived(let count):
                return count == diagnosticSelections.count
            case .alreadyArchived, .staleSelection, .outcomePending:
                return true
            case .blocked:
                return false
            }
        }

        guard let artifact = inbox.artifacts.first(where: {
            $0.state == .ready
        }), let occurrence = artifact.occurrences.first(where: {
            $0.state == .ready
        }) else {
            return false
        }
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: inbox.generation
        )
        switch await controller.importAndArchiveConflict(selection) {
        case .resolved,
             .pending,
             .copyCommittedArchivePending,
             .copyCommittedArchiveBlocked,
             .staleSelection:
            return true
        case .conflict, .rejected, .failed:
            return false
        }
    }

    private func productionAccessMayBeWaitingForICloud(
        _ access: JournalProductionAccessSnapshot
    ) -> Bool {
        access.blockers.contains { blocker in
            switch blocker {
            case .registrySnapshotUnavailable,
                 .conflictScanIncomplete,
                 .branchOperationIncomplete,
                 .canonicalDiagnostics:
                return true
            case .inspectionTemporarilyUnavailable:
                return true
            case .branchHistoryUnverified:
                // The approval that authorizes another device's event may not
                // have downloaded yet; requesting the control plane fetches it.
                return true
            case .registry(let reason):
                return reason == .temporarilyUnavailable || reason == .cancelled
                    || reason == .lineageIncomplete
            default:
                return false
            }
        }
    }

    @discardableResult
    private func requestProductionICloudMaterialization() async -> Bool {
        let rootURL = store.rootURL
        guard JournalStore.isAppICloudContainerRoot(rootURL) else { return false }
        let deviceName = Self.appDeviceName
        await Task.detached(priority: .utility) {
            let materializationStore = JournalStore(
                rootURL: rootURL,
                deviceName: deviceName
            )
            materializationStore
                .requestUbiquitousProductionControlPlaneDownload(limit: 256)
        }.value
        return true
    }

    private func requestProductionControlPlaneDownloadInBackground() {
        let rootURL = store.rootURL
        guard JournalStore.isAppICloudContainerRoot(rootURL) else { return }
        let deviceName = Self.appDeviceName
        Task.detached(priority: .utility) {
            JournalStore(rootURL: rootURL, deviceName: deviceName)
                .requestUbiquitousProductionControlPlaneDownload(limit: 256)
        }
    }

    /// The backup copies the whole journal root, including archive folders
    /// this device never reads; ask iCloud for every file it still lacks.
    private func requestProductionBackupSourceMaterialization() async {
        let rootURL = store.rootURL
        guard JournalStore.isAppICloudContainerRoot(rootURL) else { return }
        let deviceName = Self.appDeviceName
        await Task.detached(priority: .utility) {
            JournalStore(rootURL: rootURL, deviceName: deviceName)
                .requestUbiquitousBackupSourceDownload()
        }.value
    }

    /// Turns the Core safety protocol into a zero-configuration product flow.
    /// Core still requires explicit, durable registration, exact-generation
    /// backup evidence, and an approval ticket; the app performs those steps
    /// on the user's behalf because they are implementation details, not user
    /// preferences. Recoverable legacy artifacts are first backed up and then
    /// moved into Core's byte-exact reversible archives. Unsafe, unavailable,
    /// or racing artifacts still fail closed for explicit review.
    func ensureProductionWritingReady(isAutomaticRetry: Bool = false) async {
        // Until the iCloud container attaches, the open root is the
        // app-local bootstrap folder, which never syncs. Settings' Try Again
        // used to activate a writer there, so journal, template and place
        // name changes landed in a folder nothing copies to iCloud.
        guard !isOfficialICloudJournalUnavailable else { return }
        guard !isUpdatingProductionAccess else { return }
        isUpdatingProductionAccess = true
        writerTrace("ensure begin automaticRetry=\(isAutomaticRetry) live=\(liveProductionWriter != nil) canMutate=\(canMutateJournal)")
        if !isAutomaticRetry {
            productionWritingRetryAttempt = 0
        }
        var shouldRestartAfterRootRebind = false
        defer {
            writerTrace("ensure end canMutate=\(canMutateJournal) diag=\(writerUnavailableDiagnostic)")
            isUpdatingProductionAccess = false
            if shouldRestartAfterRootRebind {
                scheduleProductionWritingPreparation()
            }
        }

        let rebindOutcome = await rebindManagedICloudRootIfNeeded(
            reason: "automatic writing setup"
        )
        guard rebindOutcome != .failed else {
            scheduleProductionWritingRetryIfStillBlocked()
            return
        }
        if rebindOutcome == .rebound {
            // `transitionJournalRoot` invalidates all work scoped to the old
            // descriptor. Do not continue on this now-cancelled task; schedule
            // a fresh pass for the newly retained root after the updating flag
            // is released.
            shouldRestartAfterRootRebind = true
            return
        }
        guard let controller = productionAccessController,
              let provider = productionBackupProvider,
              let installIdentity = appInstallIdentity else {
            statusMessage = "Daypost could not finish preparing this journal."
            return
        }

        do {
            // With a live writer every durable step already completed, so
            // a pass is one inspection. Otherwise resume them, and reuse the
            // resumed inspection when it is already writable.
            var resumedWritable: JournalProductionAccessSnapshot?
            if !isLiveProductionWriterCurrent(for: controller) {
                // Inspection reads the hidden control plane, which iOS keeps
                // as placeholders until asked. Ask now rather than only after
                // an inspection has already failed on it.
                requestProductionControlPlaneDownloadInBackground()
                // An already activated journal is writable at the first look;
                // resuming registration and activation first cost two more
                // full inspections (seconds each on a phone) before writing
                // could start on every launch.
                let startedAt = ProcessInfo.processInfo.systemUptime
                let firstLook = await controller.inspect()
                writerTrace("first inspect took \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - startedAt))s writable=\(firstLook.isWritable)")
                if firstLook.isWritable {
                    resumedWritable = firstLook
                } else {
                    _ = try? await controller.resumeRegistration()
                    resumedWritable = (try? await controller.resumeActivation())
                        .flatMap { $0.isWritable ? $0 : nil }
                }
            }
            // The inspection the loop settled on, handed to the final refresh.
            var settledAccess: JournalProductionAccessSnapshot?
            let iCloudRetryDelays: [UInt64] = [1, 2, 3, 5, 8, 13, 21]
            var iCloudRetryIndex = 0
            /// One step of the in-pass wait for iCloud: request the control
            /// plane and sleep. False once the steps are spent.
            func waitForICloud() async -> Bool {
                guard iCloudRetryIndex < iCloudRetryDelays.count,
                      await requestProductionICloudMaterialization() else {
                    return false
                }
                let delay = iCloudRetryDelays[iCloudRetryIndex]
                iCloudRetryIndex += 1
                writerTrace("waiting for iCloud \(delay)s")
                try? await scheduler.sleep(nanoseconds: delay * 1_000_000_000)
                return true
            }

            for attempt in 0..<64 {
                guard !Task.isCancelled else { return }
                let access: JournalProductionAccessSnapshot
                if attempt == 0, let resumedWritable {
                    access = resumedWritable
                } else {
                    access = await controller.inspect()
                }
                writerTrace("loop \(attempt) phase=\(access.phase) writable=\(access.isWritable) blockers=\(String(describing: access.blockers).prefix(160))")
                if access.isWritable {
                    productionAccessSnapshot = access
                    settledAccess = access
                    break
                }

                if let replacesCurrentRegistration = automaticRegistrationReplacement(
                    for: access,
                    installIdentity: installIdentity
                ) {
                    do {
                        let registration = try await controller.issueRegistrationTicket(
                            replacingCurrentRegistration: replacesCurrentRegistration
                        )
                        _ = try await controller.registerDevice(registration)
                    } catch let error as JournalProductionAccessError
                        where attempt < 63 && error == .staleTicket {
                        continue
                    }
                    continue
                }

                // iCloud uploads the two files of a new entry independently,
                // so another device's entry can briefly look like an orphan
                // half. Archiving it then would move a live entry out of the
                // journal; let the in-pass wait run out first.
                if access.blockers.contains(.canonicalDiagnostics),
                   await waitForICloud() {
                    guard !Task.isCancelled else { return }
                    continue
                }
                if try await automaticallyArchiveCanonicalDiagnostics(
                    for: access,
                    controller: controller,
                    provider: provider
                ) {
                    continue
                }

                if try await automaticallyRemediateConflictCopies(
                    for: access,
                    controller: controller,
                    provider: provider
                ) {
                    continue
                }

                if access.phase == .approvalPending
                    || access.phase == .baselineBootstrap {
                    // Core resumes only with backup evidence for the exact
                    // current inventory and never creates it, so this step
                    // used to throw and stop setup. On an activated journal
                    // the usual cause is another device's new entry whose
                    // revision event has not downloaded yet; baselining that
                    // entry here would fork its history. Wait for the control
                    // plane first, then back up and expand the baseline.
                    if access.phase == .baselineBootstrap,
                       access.blockers.contains(where: {
                           if case .backup = $0 { return true }
                           return false
                       }),
                       await waitForICloud() {
                        guard !Task.isCancelled else { return }
                        continue
                    }
                    guard try await ensureVerifiedAutomaticBackup(
                        for: access,
                        controller: controller,
                        provider: provider
                    ) else {
                        productionAccessSnapshot = access
                        settledAccess = access
                        break
                    }
                    do {
                        _ = try await controller.resumeActivation()
                    } catch let error as JournalProductionAccessError
                        where attempt < 63
                            && (
                                error == .staleTicket
                                    || error == .blocked(.backup(.staleGeneration))
                            ) {
                        // The inventory moved after the backup; re-inspect,
                        // but let iCloud settle instead of re-copying the root
                        // on every iteration.
                        guard await waitForICloud() else { throw error }
                        guard !Task.isCancelled else { return }
                    }
                    continue
                }

                guard access.phase == .approvalRequired,
                      try await ensureVerifiedAutomaticBackup(
                        for: access,
                        controller: controller,
                        provider: provider
                      ) else {
                    if productionAccessMayBeWaitingForICloud(access),
                       await waitForICloud() {
                        guard !Task.isCancelled else { return }
                        continue
                    }
                    productionAccessSnapshot = access
                    settledAccess = access
                    break
                }

                do {
                    let approval = try await controller
                        .issueAutomaticApprovalTicketForCurrentDevice()
                    productionAccessSnapshot = try await controller.activate(
                        approval
                    )
                    continue
                } catch let error as JournalProductionAccessError
                    where attempt < 63
                        && (
                            error == .staleTicket
                                || error == .blocked(.backup(.staleGeneration))
                        ) {
                    // iCloud may have changed the exact inventory while the
                    // snapshot was being created. Re-inspect and bind fresh
                    // evidence; the bounded loop remains safely read-only if
                    // the container never settles.
                    continue
                }
            }

            await refreshProductionAccess(
                resumeDurableIntent: false,
                inspected: settledAccess
            )
            lastProductionSetupFailure = nil
            if productionAccessSnapshot?.isWritable == true, canMutateJournal {
                statusMessage = "Journal ready"
                scheduleFirstInstallDraftPromotionIfNeeded()
            } else if productionAccessSnapshot?.isWritable == true {
                // Access is approved but the writer was not installed; say
                // which piece is missing instead of reporting "ready".
                lastProductionSetupFailure =
                    "Writing is approved but not ready yet (\(writerUnavailableDiagnostic))."
                statusMessage = "Journal setup needs attention"
            } else if isProductionAccessWaitingForICloud {
                statusMessage = "Finishing iCloud sync in the background"
            } else if productionAccessSnapshot?.phase == .conflictRemediation {
                statusMessage = "Journal needs attention before editing can continue"
            } else {
                statusMessage = "Journal setup needs attention"
            }
            scheduleProductionWritingRetryIfStillBlocked()
        } catch {
            let access = await controller.inspect()
            productionAccessSnapshot = access
            await refreshProductionAccess(
                resumeDurableIntent: false,
                inspected: access
            )
            lastProductionSetupFailure = error.userSafeDescription
            statusMessage = "Daypost could not finish preparing this journal: \(error.userSafeDescription)"
            scheduleProductionWritingRetryIfStillBlocked()
        }
    }

    func prepareThisDeviceForProductionWriting() async {
        guard !isOfficialICloudJournalUnavailable else { return }
        guard !isUpdatingProductionAccess else { return }
        isUpdatingProductionAccess = true
        defer { isUpdatingProductionAccess = false }
        let rebindOutcome = await rebindManagedICloudRootIfNeeded(
            reason: "device preparation"
        )
        guard rebindOutcome != .failed else { return }
        guard let controller = productionAccessController else {
            statusMessage = "Production access is unavailable for this journal."
            return
        }
        do {
            let replacingRegistration = rebindOutcome == .rebound
                || productionAccessSnapshot?.blockers.contains(
                    .currentDeviceRegistrationRequired
                ) == true
            let ticket = try await controller.issueRegistrationTicket(
                replacingCurrentRegistration: replacingRegistration
            )
            productionAccessSnapshot = try await controller.registerDevice(ticket)
            statusMessage = "This device is prepared for revision-safe writing"
            await refreshProductionAccess(resumeDurableIntent: false)
        } catch {
            productionAccessSnapshot = await controller.inspect()
            statusMessage = error.userSafeDescription
        }
    }

    func activateProductionWriting() async {
        guard !isOfficialICloudJournalUnavailable else { return }
        guard !isUpdatingProductionAccess else { return }
        isUpdatingProductionAccess = true
        defer { isUpdatingProductionAccess = false }
        switch await rebindManagedICloudRootIfNeeded(reason: "safe writing activation") {
        case .failed:
            return
        case .rebound:
            statusMessage = "The iCloud journal folder was reopened. Prepare this device again before activating safe writing."
            return
        case .unchanged:
            break
        }
        guard let controller = productionAccessController,
              let installIdentity = appInstallIdentity else {
            statusMessage = "Production access is unavailable for this journal."
            return
        }
        do {
            _ = installIdentity
            let ticket = try await controller
                .issueAutomaticApprovalTicketForCurrentDevice()
            productionAccessSnapshot = try await controller.activate(ticket)
            await refreshProductionAccess(resumeDurableIntent: false)
            if productionAccessSnapshot?.isWritable == true {
                statusMessage = "Revision-safe writing is active"
            } else if productionAccessSnapshot?.phase == .conflictRemediation {
                statusMessage = "Writing remains blocked until conflict copies are reviewed"
            }
        } catch {
            productionAccessSnapshot = await controller.inspect()
            statusMessage = error.userSafeDescription
        }
    }

    /// `inspected` lets a setup pass hand over the inspection it just made
    /// instead of paying for another full one.
    func refreshProductionAccess(
        resumeDurableIntent: Bool = true,
        inspected: JournalProductionAccessSnapshot? = nil
    ) async {
        switch await rebindManagedICloudRootIfNeeded(reason: "editing safety refresh") {
        case .failed, .rebound:
            return
        case .unchanged:
            break
        }
        guard let controller = productionAccessController else { return }
        // The app-local bootstrap folder open before the iCloud container
        // attaches never syncs; it never resumes or gets a writer (a durable
        // intent left by an older build would otherwise re-enable one on
        // every foreground return).
        let allowsWriter = !isOfficialICloudJournalUnavailable
        // A writer this process installed means registration and activation
        // already completed durably; there is nothing to resume.
        let hasLiveWriter = isLiveProductionWriterCurrent(for: controller)
        writerTrace("refresh begin live=\(hasLiveWriter) resumeIntent=\(resumeDurableIntent) inspected=\(inspected != nil)")
        defer { writerTrace("refresh end canMutate=\(canMutateJournal) diag=\(productionMutationServiceDiagnostic)") }
        let access: JournalProductionAccessSnapshot
        if let inspected {
            access = inspected
        } else if resumeDurableIntent, !hasLiveWriter, allowsWriter {
            _ = try? await controller.resumeRegistration()
            do {
                access = try await controller.resumeActivation()
            } catch {
                access = await controller.inspect()
            }
        } else {
            access = await controller.inspect()
        }
        productionAccessSnapshot = access
        if allowsWriter, access.isWritable,
           isLiveProductionWriterCurrent(for: controller),
           access.registryGeneration == liveProductionWriter?.registryGeneration {
            // Same root, same session, same registry generation, and still
            // writable: the live writer and its fence are exactly what a
            // rebuild would produce. Revoking it on every foreground return
            // and setup pass made "Not backed up" flash while nothing changed.
            journalFolderHealth = .writable(clock.now())
            await refreshAuthoritativeBranchSnapshot()
            await refreshConflictInbox()
            return
        }
        writerTrace("refresh revokes live writer: writable=\(access.isWritable) generation=\(String(describing: access.registryGeneration).prefix(40)) liveGeneration=\(String(describing: liveProductionWriter?.registryGeneration).prefix(40))")
        liveProductionWriter = nil
        // Revoke the previous session's app-level write predicate before any
        // suspension that prepares or installs the newly inspected session.
        // A failed downgrade/replacement must leave the old actor unusable for
        // new UI mutation admission even if it still carries `.write`.
        repositoryWriterAvailability = .writerActivationRequired
        if let reason = repositoryWriterAvailability.unavailableReason {
            journalFolderHealth = .readOnly(reason, clock.now())
        }
        if !allowsWriter {
            productionMutationServiceDiagnostic =
                "not requested - the iCloud journal is not attached"
        } else if access.isWritable {
            do {
                productionMutationServiceDiagnostic = "preparing"
                let buildStartedAt = ProcessInfo.processInfo.systemUptime
                let repository = try await controller.makeMutationRepository()
                writerTrace("makeMutationRepository took \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - buildStartedAt))s")
                guard await replaceRepositorySession(
                    with: repository,
                    isWritable: true,
                    transitionLabel: "Activating journal writer"
                ) else {
                    productionMutationServiceDiagnostic =
                        "writer repository session transition did not commit"
                    return
                }
                repositoryWriterAvailability = .writable
                journalFolderHealth = .writable(clock.now())
                productionMutationServiceDiagnostic = "ready"
                if let generation = access.registryGeneration,
                   let sessionID = repositorySession?.id {
                    liveProductionWriter = (
                        controller: ObjectIdentifier(controller),
                        sessionID: sessionID,
                        registryGeneration: generation
                    )
                }
                if statusMessage.localizedCaseInsensitiveContains("syncing")
                    || statusMessage.localizedCaseInsensitiveContains("preparing")
                    || statusMessage.localizedCaseInsensitiveContains("disabled")
                    || statusMessage.localizedCaseInsensitiveContains("read-only") {
                    statusMessage = "Journal ready"
                }
                let tailStartedAt = ProcessInfo.processInfo.systemUptime
                await refreshAuthoritativeBranchSnapshot()
                writerTrace("branch snapshot took \(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - tailStartedAt))s")
                await refreshConflictInbox()
                writerTrace("conflict inbox done at +\(String(format: "%.1f", ProcessInfo.processInfo.systemUptime - tailStartedAt))s")
                return
            } catch {
                // Do not silently collapse a live-writer construction failure
                // into the same presentation as an unapproved journal. The
                // content-free description is included in Copy Diagnostics so
                // an installed-device failure is actionable without exposing
                // titles, bodies, paths, or entry IDs.
                productionMutationServiceDiagnostic = error.userSafeDescription
            }
        } else {
            productionMutationServiceDiagnostic = "not requested - editing safety is not writable"
        }

        if repositorySession?.capabilities.contains(.write) == true {
            let readOnlyRepository = await controller.makeReadOnlyRepository()
            guard await replaceRepositorySession(
                with: readOnlyRepository,
                isWritable: false,
                transitionLabel: "Disabling journal writer"
            ) else {
                productionMutationServiceDiagnostic =
                    "read-only repository session transition did not commit"
                return
            }
        }
        await refreshAuthoritativeBranchSnapshot()
        await refreshConflictInbox()
        // A foreground return or a rejected mutation that finds writing off
        // used to stay read-only until the next launch or Try Again. Hand it
        // to the automatic setup pass, which waits for iCloud and retries.
        if allowsWriter, !isUpdatingProductionAccess,
           productionWritingPreparationTask == nil {
            scheduleProductionWritingPreparation()
        }
    }

    private func isLiveProductionWriterCurrent(
        for controller: JournalProductionAccessController
    ) -> Bool {
        guard let liveProductionWriter,
              liveProductionWriter.controller == ObjectIdentifier(controller),
              liveProductionWriter.sessionID == repositorySession?.id,
              productionMutationServiceDiagnostic == "ready" else {
            return false
        }
        return canMutateJournal
    }

    /// Overlapping requests, as when iCloud delivers changes in a burst, share
    /// one further run instead of each reading the whole history.
    func refreshAuthoritativeBranchSnapshot() async {
        await branchRefresh.run { [weak self] in
            await self?.performBranchSnapshotRefresh()
        }
    }

    private func performBranchSnapshotRefresh() async {
        guard let expectedRootID = journalRepositoryRootID,
              let repositorySession else { return }
        let expectedRepositorySessionID = repositorySession.id
        let repository = repositorySession.repository
        let result: Result<JournalEntryBranchSnapshot, Error>
        do {
            result = .success(try await repository.branchSnapshot())
        } catch {
            result = .failure(error)
        }
        // Decoded off the main actor; only the finished result is published.
        let dates = await (try? result.get())?
            .verifiedCreationDatesOffMain(cache: creationDateCache) ?? [:]
        guard journalRepositoryRootID == expectedRootID,
              self.repositorySession?.id == expectedRepositorySessionID else { return }
        switch result {
        case .success(let snapshot):
            setAuthoritativeBranchSnapshot(snapshot, creationDates: dates)
        case .failure(let error):
            setAuthoritativeBranchSnapshot(nil, creationDates: [:])
            statusMessage = error.userSafeDescription
        }
    }

    private func replaceRepositorySession(
        with repository: any JournalRepository,
        isWritable: Bool,
        transitionLabel: String
    ) async -> Bool {
        guard let current = repositorySession else { return false }
        guard let transition = mutationAdmissionGate.closeAdmission(
            for: current.id
        ) else {
            return false
        }
        let drainOutcome = await mutationAdmissionGate.waitUntilDrained(
            for: transition,
            timeout: .seconds(8)
        )
        let effectiveDrainOutcome: JournalSessionMutationGate.DrainWaitOutcome =
            Task.isCancelled ? .cancelled : drainOutcome
        guard effectiveDrainOutcome == .drained else {
            _ = mutationAdmissionGate.cancelTransition(transition)
            recordRootDrainFailure(
                label: transitionLabel,
                outcome: effectiveDrainOutcome
            )
            return false
        }
        guard mutationAdmissionGate.claimAfterDrain(transition) else {
            return false
        }
        guard repositorySession?.id == current.id else {
            _ = mutationAdmissionGate.cancelTransition(
                transition,
                reopenPreviousSession: false
            )
            return false
        }

        let currentGeneration = max(
            repositorySessionGeneration,
            current.id.generation
        )
        guard currentGeneration < UInt64.max else {
            _ = mutationAdmissionGate.cancelTransition(transition)
            statusMessage = "The journal repository session generation is exhausted. Restart before writing."
            return false
        }
        var capabilities = current.capabilities
        if isWritable {
            capabilities.insert(.write)
        } else {
            capabilities.remove(.write)
        }
        do {
            let replacement = try current.replacingRepository(
                repository,
                generation: currentGeneration + 1,
                capabilities: capabilities
            )
            guard mutationAdmissionGate.finishTransition(
                transition,
                currentSession: replacement.id
            ) else {
                return false
            }
            repositorySessionGeneration = replacement.id.generation
            repositorySession = replacement
            return true
        } catch {
            _ = mutationAdmissionGate.cancelTransition(transition)
            statusMessage = error.userSafeDescription
            return false
        }
    }

    private func setAuthoritativeBranchSnapshot(
        _ snapshot: JournalEntryBranchSnapshot?,
        creationDates: [EntryID: Date]
    ) {
        authoritativeBranchSnapshot = snapshot
        verifiedCreationDatesByEntryID = creationDates
        if entryCreationMetadataGeneration < UInt64.max {
            entryCreationMetadataGeneration += 1
        }
    }

    func verifiedCreationDate(for entry: JournalEntry) -> Date? {
        if let carried = entry.sidecar.createdAt {
            return carried
        }
        if let localDraft = firstInstallDrafts.first(where: {
            $0.entryID.description == entry.id
        }) {
            return localDraft.createdAt
        }
        let logicalID = versionedState.logicalID(storageID: entry.id)
            ?? timelineCatalogEntriesByStorageID[entry.id]?.id
            ?? entry.sidecar.logicalEntryID
        guard let logicalID else { return nil }
        return verifiedCreationDatesByEntryID[logicalID]
    }

    func resolveAuthoritativeBranchConflict(
        _ selectedConflict: JournalEntryBranchConflict,
        strategy: AuthoritativeBranchResolutionStrategy
    ) async {
        guard resolvingAuthoritativeBranchEntryID == nil else { return }
        guard !hasUnsavedEditorDraft else {
            statusMessage = "Save the current draft first."
            return
        }
        guard let snapshot = authoritativeBranchSnapshot,
              let conflict = snapshot.conflicts.first(where: {
                  $0.entryID == selectedConflict.entryID
              }),
              conflict.heads.map(\.eventHash).sorted()
                == selectedConflict.heads.map(\.eventHash).sorted(),
              let controller = productionAccessController,
              let session = rootCoordinator.snapshot().currentSession,
              let expectedRepositorySessionID = repositorySession?.id,
              let expectedRootID = journalRepositoryRootID else {
            statusMessage = "The versions changed. Try again."
            return
        }
        let resolution: JournalBranchResolution
        do {
            resolution = try Self.authoritativeResolution(
                for: conflict,
                strategy: strategy
            )
        } catch {
            statusMessage = "These versions could not be read safely."
            return
        }
        guard let admission = mutationAdmissionGate.acquire(
            for: expectedRepositorySessionID
        ) else {
            statusMessage = "A journal folder transition is in progress."
            return
        }
        resolvingAuthoritativeBranchEntryID = conflict.entryID
        let rootURL = store.rootURL
        let service: JournalBranchConflictResolutionService
        do {
            service = try await controller.makeBranchConflictResolutionService()
        } catch {
            resolvingAuthoritativeBranchEntryID = nil
            mutationAdmissionGate.release(admission)
            statusMessage = error.userSafeDescription
            await refreshProductionAccess(resumeDurableIntent: false)
            return
        }

        var outcome = await service.resolve(
            entryID: conflict.entryID,
            expectedHeadHashes: conflict.heads.map(\.eventHash).sorted(),
            expectedLocators: snapshot.historicalLocators(for: conflict.entryID),
            resolution: resolution
        )
        for _ in 0..<20 {
            guard case .pending(let operation) = outcome else { break }
            try? await scheduler.sleep(nanoseconds: 250_000_000)
            outcome = await service.reconcile(operation)
        }
        mutationAdmissionGate.release(admission)
        resolvingAuthoritativeBranchEntryID = nil
        guard rootCoordinator.isCurrent(session),
              repositorySession?.id == expectedRepositorySessionID,
              journalRepositoryRootID == expectedRootID,
              store.rootURL.standardizedFileURL == rootURL.standardizedFileURL else {
            return
        }

        switch outcome {
        case .committed(let changes):
            _ = await applyRepositoryChanges(changes)
            statusMessage = "Versions merged."
            publishRepositoryMutationCompletion()
        case .conflict(let current):
            _ = await applyRepositoryChanges(
                JournalMutationChangeSet(upserts: [current])
            )
            statusMessage = "The versions changed. Try again."
        case .pending:
            statusMessage = "Merge saved. Finishing…"
        case .requiresSnapshot:
            statusMessage = "Merged. Refreshing…"
        case .rejected(let rejection):
            statusMessage = Self.repositoryRejectionMessage(rejection)
        case .failed(let failure):
            statusMessage = failure.errorDescription
                ?? "The merge failed."
        }
        await refreshProductionAccess(resumeDurableIntent: false)
        if case .committed = outcome,
           authoritativeBranchConflicts.isEmpty {
            _ = await reloadEntriesBounded(
                reason: "authoritative branch resolution",
                purpose: .externalChange,
                timeout: .seconds(5)
            )
        }
    }

    private static func authoritativeResolution(
        for conflict: JournalEntryBranchConflict,
        strategy: AuthoritativeBranchResolutionStrategy
    ) throws -> JournalBranchResolution {
        let orderedHeads = conflict.heads.sorted { $0.eventHash < $1.eventHash }
        switch strategy {
        case .keepHead(let eventHash):
            guard let head = orderedHeads.first(where: {
                $0.eventHash == eventHash
            }) else {
                throw JournalCommandValidationError.invalidBranchResolution
            }
            switch head.event.payload {
            case .tombstone:
                return .tombstone
            case .snapshot(let content):
                return .snapshot(
                    JournalBranchResolutionContent(
                        versionedEntry: try content.reconstructedVersionedEntry(
                            entryID: conflict.entryID
                        )
                    )
                )
            }

        case .mergeAllText:
            let entries = try orderedHeads.compactMap {
                head -> (hash: String, entry: VersionedEntry)? in
                guard case .snapshot(let content) = head.event.payload else {
                    return nil
                }
                return (
                    head.eventHash,
                    try content.reconstructedVersionedEntry(
                        entryID: conflict.entryID
                    )
                )
            }
            guard !entries.isEmpty else {
                throw JournalCommandValidationError.invalidBranchResolution
            }
            let orderedEntries = entries.sorted {
                if $0.entry.entry.sidecar.updatedAt
                    != $1.entry.entry.sidecar.updatedAt {
                    return $0.entry.entry.sidecar.updatedAt
                        < $1.entry.entry.sidecar.updatedAt
                }
                return $0.hash < $1.hash
            }
            let base = orderedEntries.last!.entry
            // Shared paragraphs appear once; nothing either device wrote is
            // dropped.
            let body = JournalBranchTextMerge.merge(
                orderedEntries.map { $0.entry.entry.body }
            )
            let allMedia = JournalMediaRefMerge.merge(
                orderedEntries.flatMap { $0.entry.entry.sidecar.mediaRefs }
            )
            func subset(_ source: [MediaRef]) -> [MediaRef] {
                allMedia.filter { candidate in
                    source.contains {
                        $0.stableKey == candidate.stableKey
                            || $0.representsSameMedia(as: candidate)
                    }
                }
            }
            let pinned = subset(
                orderedEntries.flatMap { $0.entry.entry.sidecar.pinnedMedia }
            )
            let pinnedKeys = Set(pinned.map(\.stableKey))
            let hidden = subset(
                orderedEntries.flatMap { $0.entry.entry.sidecar.hiddenMedia }
            ).filter { !pinnedKeys.contains($0.stableKey) }
            return .snapshot(
                JournalBranchResolutionContent(
                    locator: base.locator,
                    title: base.entry.sidecar.title,
                    body: body,
                    isStarred: orderedEntries.contains {
                        $0.entry.entry.sidecar.isStarred
                    },
                    pinnedMedia: pinned,
                    hiddenMedia: hidden,
                    mediaRefs: allMedia,
                    isTrashed: orderedEntries.allSatisfy {
                        $0.entry.entry.sidecar.isTrashed
                    }
                )
            )
        }
    }

    func refreshConflictInbox() async {
        guard !isRefreshingConflictInbox,
              let expectedRootID = journalRepositoryRootID,
              let expectedRepositorySessionID = repositorySession?.id else { return }
        let rootURL = store.rootURL
        isRefreshingConflictInbox = true
        defer { isRefreshingConflictInbox = false }
        let result = await Task.detached(priority: .utility) {
            Result {
                try JournalConflictInboxScanner(rootURL: rootURL).scan()
            }
        }.value
        guard journalRepositoryRootID == expectedRootID,
              repositorySession?.id == expectedRepositorySessionID,
              store.rootURL.standardizedFileURL == rootURL.standardizedFileURL else {
            return
        }
        switch result {
        case .success(let snapshot):
            conflictInboxSnapshot = snapshot
        case .failure(let error):
            conflictInboxSnapshot = nil
            statusMessage = error.userSafeDescription
        }
    }

    func importConflictCopy(
        artifact: JournalConflictArtifact,
        occurrence: JournalConflictOccurrence
    ) async {
        guard importingConflictOccurrenceToken == nil else { return }
        guard !hasUnsavedEditorDraft else {
            statusMessage = "Save or resolve the current draft before importing a conflict copy."
            return
        }
        guard artifact.state == .ready,
              occurrence.state == .ready,
              let snapshot = conflictInboxSnapshot,
              snapshot.artifacts.contains(where: { $0.id == artifact.id }),
              let controller = productionAccessController,
              productionAccessSnapshot?.phase == .conflictRemediation,
              let session = rootCoordinator.snapshot().currentSession,
              let expectedRepositorySessionID = repositorySession?.id,
              let expectedRootID = journalRepositoryRootID else {
            statusMessage = "Refresh the Conflict Inbox before importing this copy."
            return
        }
        guard let admission = mutationAdmissionGate.acquire(
            for: expectedRepositorySessionID
        ) else {
            statusMessage = "A journal folder transition is in progress."
            return
        }
        importingConflictOccurrenceToken = occurrence.token
        let rootURL = store.rootURL
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: snapshot.generation
        )
        let resolution = await controller.importAndArchiveConflict(selection)
        mutationAdmissionGate.release(admission)
        importingConflictOccurrenceToken = nil

        guard rootCoordinator.isCurrent(session),
              repositorySession?.id == expectedRepositorySessionID,
              journalRepositoryRootID == expectedRootID,
              store.rootURL.standardizedFileURL == rootURL.standardizedFileURL else {
            return
        }
        switch resolution {
        case .resolved(let changes, sourceArchived: true):
            if await applyRepositoryChanges(changes) {
                statusMessage = "Imported a conflict-safe copy and archived its source files."
            } else {
                _ = await reloadEntriesBounded(
                    reason: "conflict copy import",
                    purpose: .externalChange,
                    timeout: .seconds(5)
                )
                statusMessage = "The conflict was resolved; Daypost refreshed its projection."
            }
            publishRepositoryMutationCompletion()
        case .resolved:
            statusMessage = "The conflict source archive could not be verified."
        case .copyCommittedArchivePending(let changes):
            _ = await applyRepositoryChanges(changes)
            statusMessage = "The copy is safe; source archiving is still being confirmed. Refresh and retry."
            publishRepositoryMutationCompletion()
        case .copyCommittedArchiveBlocked(let changes):
            _ = await applyRepositoryChanges(changes)
            statusMessage = "The copy is safe, but source archiving was blocked. The source files remain untouched."
            publishRepositoryMutationCompletion()
        case .conflict(let current):
            _ = await applyRepositoryChanges(
                JournalMutationChangeSet(upserts: [current])
            )
            statusMessage = "The deterministic conflict copy changed elsewhere and was left untouched."
        case .pending:
            statusMessage = "Conflict copy import is still being confirmed. Refresh and retry safely."
        case .rejected(let rejection):
            statusMessage = Self.repositoryRejectionMessage(rejection)
        case .staleSelection:
            statusMessage = "The conflict files changed. The stale import was blocked."
        case .failed(let failure):
            statusMessage = failure.errorDescription ?? "The conflict copy import failed."
        }
        await refreshProductionAccess(resumeDurableIntent: false)
    }

    func backupJournalToExternal() async {
        #if os(iOS)
        statusMessage = "External journal backup is available in the Mac app."
        return
        #else
        guard let destination = externalBackupRootURL else {
            let message = externalBackupPath
                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Choose an external backup folder first."
                : "Choose Backup Folder once to restore durable access to this folder."
            externalBackupStatusMessage = message
            statusMessage = message
            return
        }
        guard !isBackingUpJournal else { return }
        isBackingUpJournal = true
        externalBackupStatusMessage = "Creating and verifying backup..."
        defer { isBackingUpJournal = false }
        let source = store.rootURL
        do {
            let backupService = try JournalBackupService.production(
                sourceRootURL: source,
                destinationRootURL: destination
            )
            let result = try await runBackupOperation(
                "Backing up journal",
                pendingAfterSeconds: 45
            ) {
                try await backupService.createBackup()
            }
            let message = "Verified journal backup updated (\(result.fileCount) files)"
            externalBackupStatusMessage = message
            statusMessage = message
        } catch {
            let message = error.userSafeDescription
            externalBackupStatusMessage = "Backup failed: \(message)"
            statusMessage = message
        }
        #endif
    }

    func scanExternalMedia(limit: Int = 2500) async {
        #if os(iOS)
        statusMessage = "External SSD indexing is available in the Mac app."
        return
        #else
        guard !externalRootPath.isEmpty else { return }
        guard let scanSession = rootCoordinator.snapshot().currentSession else { return }
        let targetDate = selectedDate
        let target = entryMutationTarget(storageID: selectedEntry.id)
        isScanningExternalMedia = true
        defer { isScanningExternalMedia = false }
        let root = URL(fileURLWithPath: externalRootPath, isDirectory: true)
        do {
            let externalIndex = externalIndex
            let scan = try await runStoreIO("Scanning external media", timeoutSeconds: 45) {
                try externalIndex.scanIncrementally(root: root, limit: limit)
            }
            let candidates = scan.candidates
            let refs = candidates
                .filter { candidate in
                    guard let creationDate = candidate.mediaRef.creationDate else { return false }
                    return Calendar.current.isDate(creationDate, inSameDayAs: targetDate)
                }
                .map(\.mediaRef)
            guard rootCoordinator.isCurrent(scanSession) else { return }
            guard !hasUnsavedEditorDraft else {
                statusMessage = "Save the current text draft before adding external media."
                return
            }
            guard refs.isEmpty || target != nil else {
                statusMessage = "Save this entry before indexing external media."
                return
            }
            if let target, !refs.isEmpty {
                let resolution = await performRepositoryMutation(
                    "Adding external media refs",
                    expectedRootSession: target.rootSession,
                    expectedRepositorySessionID: target.repositorySessionID,
                    requiresCleanEditorDraft: true
                ) { service in
                    await service.applyMedia(
                        base: target.base,
                        mutation: .refreshMetadata(refs: refs)
                    )
                }
                guard case .committed = resolution else { return }
            }
            guard rootCoordinator.isCurrent(scanSession) else { return }
            statusMessage = "Indexed \(candidates.count) external media candidates (\(scan.reusedCandidateCount) unchanged)"
        } catch {
            statusMessage = error.userSafeDescription
        }
        #endif
    }

    private func migrateLegacyVisibleICloudDriveJournalIfNeeded() async {
        #if os(macOS)
        legacyJournalMigrationState = .notRequired
        guard JournalStore.isAppICloudContainerRoot(store.rootURL) else { return }
        let legacyRoot = JournalStore.legacyVisibleICloudDriveRootURL()
        let destinationRoot = store.rootURL
        guard legacyRoot.standardizedFileURL.path != destinationRoot.standardizedFileURL.path,
              Self.journalRootContainsData(legacyRoot)
        else {
            return
        }
        legacyJournalMigrationState = .required
        statusMessage = "A legacy journal was found. Migration requires an explicit safe import."
        #endif
    }

    /// Every bootstrap root enters through a structured repository candidate.
    /// Failed candidates leave the bootstrapped root, defaults, and lease
    /// untouched; no entry read or write proceeds without a repository.
    private func normalizeLegacyStoreRootIfNeeded() async -> Bool {
        guard let bootstrapRootNormalization else {
            let currentRoot = store.rootURL
            return await transitionJournalRoot(
                to: currentRoot,
                bookmarkData: bootstrapBookmarkData,
                defaultsIntent: .preserve,
                allowsMissingManagedRoot: Self.allowsMissingManagedJournalRoot(currentRoot),
                successStatus: "Journal repository ready"
            )
        }
        switch bootstrapRootNormalization {
        case .legacyOrStaleRoot:
            guard let appICloudRoot = Self.preferredAppICloudRootURL() else {
                statusMessage = "Daypost iCloud container is unavailable"
                return false
            }
            return await transitionJournalRoot(
                to: appICloudRoot,
                bookmarkData: nil,
                defaultsIntent: .appDefault,
                allowsMissingManagedRoot: true,
                successStatus: "Using Daypost iCloud container"
            )

        case .staleBookmark(let bookmarkData):
            guard rootCoordinator.snapshot().currentSession != nil else {
                statusMessage = "The configured journal folder is unavailable"
                return false
            }
            let currentRoot = store.rootURL
            return await transitionJournalRoot(
                to: currentRoot,
                bookmarkData: bookmarkData,
                refreshBookmarkAfterSnapshot: true,
                defaultsIntent: .customBookmark,
                allowsMissingManagedRoot: Self.allowsMissingManagedJournalRoot(currentRoot),
                successStatus: "Journal folder access refreshed"
            )

        case .unsafeProtectedConfiguration:
            let safeRoot = Self.defaultJournalRootURL()
            return await transitionJournalRoot(
                to: safeRoot,
                bookmarkData: nil,
                defaultsIntent: .resetToDefault,
                allowsMissingManagedRoot: true,
                successStatus: "Using isolated LocalJournal storage"
            )
        }
    }

    nonisolated private static func journalRootContainsData(_ root: URL) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: root.path) else { return false }
        if fileManager.fileExists(atPath: root.appendingPathComponent("entries-index.json").path) {
            return true
        }
        let entriesRoot = root.appendingPathComponent("entries", isDirectory: true)
        guard let enumerator = fileManager.enumerator(
            at: entriesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        for case let url as URL in enumerator {
            guard url.pathExtension == "md" || url.pathExtension == "json" else { continue }
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                return true
            }
        }
        return false
    }

    nonisolated private static var opensJournalOnList: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    nonisolated private static var usesUITestLocalJournalRoot: Bool {
        #if UI_TEST_SUPPORT
        guard let testRootSuffix = ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] else {
            return false
        }
        return !testRootSuffix.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        #else
        return false
        #endif
    }

    private static func needsLegacyRootNormalization(_ url: URL) -> Bool {
        #if os(macOS)
        return JournalStore.isLegacyVisibleICloudDriveRoot(url)
            || JournalStore.isStaleAppICloudContainerRoot(url)
        #else
        return JournalStore.isStaleAppICloudContainerRoot(url)
        #endif
    }

    nonisolated private static func preferredAppICloudRootURL() -> URL? {
        #if os(macOS)
        return JournalStore.appICloudRootURL() ?? JournalStore.macAppICloudRootFallbackURL()
        #else
        return JournalStore.appICloudRootURL()
        #endif
    }

    private static func defaultJournalRootURL() -> URL {
        #if LOCALJOURNAL_LOCAL_BUILD && os(macOS)
        return JournalStore.localDevelopmentRootURL()
        #else
        return JournalStore.defaultRootURL()
        #endif
    }

    private static func isProtectedOfficialJournalRoot(_ url: URL) -> Bool {
        #if LOCALJOURNAL_LOCAL_BUILD && os(macOS)
        return JournalStore.isAppOwnedICloudContainerLikeRoot(url)
            || JournalStore.isLegacyVisibleICloudDriveRoot(url)
        #else
        return false
        #endif
    }

    private static func verifyWritableStore(_ store: JournalStore) throws {
        let directory = store.entriesRootURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Hidden, so a crash before the remove leaves a filesystem accessory
        // every reader skips, not an unknown name under entries/ that would
        // close writing on every device.
        let checkURL = directory.appendingPathComponent(".localjournal-write-check-\(UUID().uuidString).tmp")
        do {
            try Data("ok".utf8).write(to: checkURL)
            try FileManager.default.removeItem(at: checkURL)
        } catch {
            try? FileManager.default.removeItem(at: checkURL)
            throw error
        }
    }

}

private final class StoreIOContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Result<T, Error>, Never>?

    init(_ continuation: CheckedContinuation<Result<T, Error>, Never>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, Error>) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let continuation {
            continuation.resume(returning: result)
        }
    }
}

private final class TimeoutContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T?) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        if let continuation {
            continuation.resume(returning: value)
        }
    }
}
