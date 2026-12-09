import Foundation
import LocalJournalCore

enum ICloudEntryHydrationEvent: Sendable {
    case catalog(JournalTimelineCatalog)
    case inventory(ICloudEntryInventorySnapshot)
    case entries([VersionedEntry])
    case progress(ICloudEntryHydrationProgress)
    /// Shown pairs whose files left this root (permanently deleted on
    /// another device), confirmed on disk.
    case removed(Set<String>)
    /// A root-level journal file changed on another device and its newest
    /// version is local.
    case rootFileChanged(ICloudJournalRootFile)
    case offlineDraftsChanged
}

struct ICloudEntryHydrationProgress: Equatable, Sendable {
    /// Listed pairs that are authenticated and shown.
    var completed: Int
    /// Pairs the journal lists (catalog, index, or both halves discovered).
    var total: Int
    /// Listed pairs whose files exist but still cannot be read after bounded
    /// retries (for example never downloaded while offline).
    var unreadable: Int
    /// Listed pairs with no file in this root (deleted elsewhere while a
    /// stale catalog or index still lists them).
    var missingStorageIDs: Set<String>

    /// Nothing listed is still being worked on.
    var isSettled: Bool {
        completed + unreadable + missingStorageIDs.count >= total
    }
}

enum ICloudJournalRootFile: Sendable {
    case templates
    case locationNames
    case journalLibrary
}

struct ICloudEntryInventorySnapshot: Equatable, Sendable {
    /// `nil` means the index is not materialized/readable yet. An empty array
    /// is an authoritative, successfully decoded empty index.
    var activeStorageIDs: [String]?
    var trashedStorageIDs: [String]?

    var knownStorageIDs: Set<String> {
        Set((activeStorageIDs ?? []) + (trashedStorageIDs ?? []))
    }
}

private enum ICloudTargetedReadResult: Sendable {
    case entry(VersionedEntry)
    /// `filesPresent`: either half, or its download placeholder, exists.
    case unavailable(filesPresent: Bool)
}

private struct ICloudEntryIndexInventory: Equatable, Sendable {
    var activeStorageIDs: [String]?
    var trashedStorageIDs: [String]?
}

/// NSMetadataQuery delivers this callback on the explicitly configured main
/// queue, but Foundation's Notification predates Sendable annotation. The
/// wrapper documents that queue guarantee for Swift 6 isolation checking.
private struct MainQueueMetadataNotification: @unchecked Sendable {
    var value: Notification
}

/// Receives File Provider metadata updates and turns each materialized
/// Markdown/sidecar pair into an independently authenticated entry. It never
/// waits for the complete journal tree.
@MainActor
final class ICloudEntryHydrationCoordinator: NSObject {
    typealias EventHandler = @MainActor (ICloudEntryHydrationEvent) -> Void

    private let rootURL: URL
    private let persistence: JournalPersistence
    private let journalStore: JournalStore
    private let catalogStore: JournalTimelineCatalogStore
    private let fileManager: FileManager
    private let maximumConcurrentReads: Int
    private var handler: EventHandler?
    private var query: NSMetadataQuery?
    private var notificationTokens: [NSObjectProtocol] = []
    private var locatorsByStorageID: [String: StorageLocator] = [:]
    private var priorityByStorageID: [String: Int] = [:]
    private var activeReads: Set<String> = []
    /// Per-pair freshness, retry and give-up decisions (pure, unit-tested in
    /// Core). A pair stays "hydrated" while it is re-read after a change, so
    /// a remote edit never flips the journal back to loading.
    private var ledger = JournalEntryHydrationLedger()
    private var hydratedStorageIDs: Set<String> { ledger.hydratedStorageIDs }
    private var visibleStorageIDs: Set<String> = []
    private var observedMarkdownStorageIDs: Set<String> = []
    private var observedSidecarStorageIDs: Set<String> = []
    /// Rows painted from the startup cache that must be verified against
    /// this root even when no catalog or index lists them.
    private var admittedStorageIDs: Set<String> = []
    private var prefetchedStorageIDs: Set<String> = []
    private var rootFileObservations: [String: JournalEntryFileObservation] = [:]
    private var pendingRemovalStorageIDs: Set<String> = []
    private var removalConfirmationTask: Task<Void, Never>?
    private var hasGatheredMetadata = false
    private var isInventoryRereadRequested = false
    private var isCatalogRereadRequested = false
    /// `nil` preserves legacy-index streaming until a valid catalog exists.
    /// Once a catalog is available, an inventory-only basename is not admitted
    /// unless File Provider independently exposes both parts of its pair. This
    /// prevents a stale index tombstone from retrying and presenting forever.
    private var catalogStorageIDs: Set<String>?
    private var didPublishCatalogDigest: String?
    private var lastPublishedInventoryTotal: Int?
    private var selectedStorageID: String?
    private var maintenanceTask: Task<Void, Never>?
    private var inventoryReadTask: Task<Void, Never>?
    private var catalogReadTask: Task<Void, Never>?
    private var downloadFlushTask: Task<Void, Never>?
    private var entryEventFlushTask: Task<Void, Never>?
    private var metadataConsumptionTask: Task<Void, Never>?
    private var pendingMetadataItems: [NSMetadataItem] = []
    private var pendingMetadataItemIDs: Set<ObjectIdentifier> = []
    private var removedPendingMetadataItemIDs: Set<ObjectIdentifier> = []
    private var pendingMetadataItemIndex = 0
    private var pendingHydratedEntriesByStorageID: [String: VersionedEntry] = [:]
    /// Queued results that re-read a pair already on screen.
    private var pendingRereadFlushStorageIDs: Set<String> = []
    private var pendingDownloadURLsByPath: [String: URL] = [:]
    private var lastDownloadRequestAtByPath: [String: Date] = [:]
    private var lastAppliedInventory: ICloudEntryIndexInventory?
    private var nextInventoryReadNotBefore = Date.distantPast
    private var nextBulkDownloadRequestNotBefore = Date.distantPast
    private var hydrationStartedAt = Date()
    private var isInteractionActive = false
    private var isRunning = false
    private var isSuspended = false

    /// Keep File Provider work bounded to one screen until useful text is on
    /// screen. A failure inside this window stays inside it; it must not turn
    /// into a rapid scan of every entry in the journal.
    private let initialAdmissionWindowSize = 6
    private let initialAdmissionDuration: TimeInterval = 5
    /// After that window, downloads run this far ahead of the read frontier.
    private let prefetchBatchSize = 48

    init(
        rootURL: URL,
        fileManager: FileManager = .default,
        maximumConcurrentReads: Int = 8
    ) {
        self.rootURL = rootURL.standardizedFileURL
        persistence = JournalPersistence(rootURL: rootURL)
        journalStore = JournalStore(rootURL: rootURL, fileManager: fileManager)
        catalogStore = JournalTimelineCatalogStore(rootURL: rootURL)
        self.fileManager = fileManager
        self.maximumConcurrentReads = max(1, maximumConcurrentReads)
        super.init()
    }

    func start(handler: @escaping EventHandler) {
        stop()
        self.handler = handler
        isRunning = true
        resetHydrationState()
        requestDownload(at: rootURL)
        requestDownload(at: journalStore.entriesRootURL())
        requestDownload(at: journalStore.entriesIndexURL())
        requestDownload(at: journalStore.trashedEntriesIndexURL())
        requestDownload(at: catalogStore.catalogURL)
        scheduleInventoryRead(force: true)
        scheduleCatalogRead()

        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        query.notificationBatchingInterval = 0.25
        // File Provider does not guarantee that NSMetadataItemPathKey is
        // indexed before a placeholder materializes. Search this app's
        // ubiquitous scope by filename and validate returned URLs in code.
        query.predicate = NSCompoundPredicate(orPredicateWithSubpredicates: [
            NSPredicate(
                format: "%K LIKE[c] %@",
                NSMetadataItemFSNameKey,
                "*.md"
            ),
            NSPredicate(
                format: "%K LIKE[c] %@",
                NSMetadataItemFSNameKey,
                "*.json"
            ),
        ])
        let center = NotificationCenter.default
        for name: Notification.Name in [
            .NSMetadataQueryDidFinishGathering,
            .NSMetadataQueryDidUpdate,
        ] {
            notificationTokens.append(
                center.addObserver(
                    forName: name,
                    object: query,
                    queue: .main
                ) { [weak self] notification in
                    let mainQueueNotification = MainQueueMetadataNotification(
                        value: notification
                    )
                    MainActor.assumeIsolated {
                        self?.consumeQueryNotification(
                            mainQueueNotification.value
                        )
                    }
                }
            )
        }
        self.query = query
        _ = query.start()
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(
            .metadataQueryStarted
        )
        if isSuspended {
            query.disableUpdates()
        } else {
            startMaintenanceLoop()
        }
    }

    private func startMaintenanceLoop() {
        maintenanceTask?.cancel()
        maintenanceTask = Task { @MainActor [weak self] in
            await self?.runMaintenanceLoop()
        }
    }

    /// A location session keeps the process alive in background, where
    /// watching iCloud would cost battery all day. Suspending stops the
    /// periodic reads and holds metadata updates until the app is in front.
    func setSuspended(_ suspended: Bool) {
        guard suspended != isSuspended else { return }
        isSuspended = suspended
        guard isRunning else { return }
        if suspended {
            maintenanceTask?.cancel()
            maintenanceTask = nil
            query?.disableUpdates()
        } else {
            query?.enableUpdates()
            rescan()
            startMaintenanceLoop()
        }
    }

    func stop() {
        isRunning = false
        maintenanceTask?.cancel()
        maintenanceTask = nil
        inventoryReadTask?.cancel()
        inventoryReadTask = nil
        catalogReadTask?.cancel()
        catalogReadTask = nil
        downloadFlushTask?.cancel()
        downloadFlushTask = nil
        entryEventFlushTask?.cancel()
        entryEventFlushTask = nil
        metadataConsumptionTask?.cancel()
        metadataConsumptionTask = nil
        removalConfirmationTask?.cancel()
        removalConfirmationTask = nil
        pendingMetadataItems.removeAll()
        pendingMetadataItemIndex = 0
        pendingHydratedEntriesByStorageID.removeAll()
        pendingRereadFlushStorageIDs.removeAll()
        pendingDownloadURLsByPath.removeAll()
        query?.stop()
        query = nil
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
        activeReads.removeAll()
        handler = nil
    }

    func prioritize(storageID: String) {
        selectedStorageID = storageID
        if let locator = try? StorageLocator(legacyStorageBasename: storageID) {
            locatorsByStorageID[storageID] = locator
            ledger.clearBackoff(storageID: storageID)
            requestPairDownload(locator, force: true)
        }
        pumpReads()
    }

    func setVisible(storageID: String, isVisible: Bool) {
        if isVisible {
            visibleStorageIDs.insert(storageID)
        } else {
            visibleStorageIDs.remove(storageID)
            return
        }
        guard !hydratedStorageIDs.contains(storageID)
                || ledger.refreshStorageIDs.contains(storageID),
              let locator = locatorsByStorageID[storageID] else { return }
        // A row entering the viewport is an explicit foreground signal. Give
        // it one immediate attempt even if a background retry was deferred.
        ledger.clearBackoff(storageID: storageID)
        requestPairDownload(locator)
        pumpReads()
    }

    func rescan() {
        scheduleInventoryRead(force: true)
        scheduleCatalogRead(rerunIfBusy: true)
    }

    /// This device saved or deleted these pairs. A read already in flight
    /// may have seen the older files and must not overwrite the save.
    func noteLocalChanges(storageIDs: Set<String>) {
        var droppedReread = false
        for storageID in storageIDs {
            ledger.noteLocalChange(storageID: storageID)
            // A re-read still waiting for its batch may predate the save.
            if pendingRereadFlushStorageIDs.remove(storageID) != nil {
                pendingHydratedEntriesByStorageID.removeValue(forKey: storageID)
                ledger.requestReread(storageID: storageID)
                droppedReread = true
            }
        }
        if droppedReread {
            requestHighestPriorityWork()
        }
    }

    /// Rows painted from the startup cache are verified against this root
    /// even when no catalog or index lists them; an entry deleted elsewhere
    /// while this app was closed then settles as missing instead of
    /// lingering as a cached row.
    func admit(storageIDs: Set<String>) {
        var didAdmit = false
        for storageID in storageIDs {
            guard let locator = try? StorageLocator(
                legacyStorageBasename: storageID
            ) else { continue }
            if locatorsByStorageID[storageID] == nil {
                locatorsByStorageID[storageID] = locator
            }
            didAdmit = admittedStorageIDs.insert(storageID).inserted
                || didAdmit
        }
        guard isRunning, didAdmit else { return }
        publishInventoryProgressIfNeeded(force: true)
        requestHighestPriorityWork()
    }

    /// Keep File Provider discovery moving while an editor is on screen, but
    /// reserve most main-actor turns and I/O slots for the user's finger. The
    /// coordinator returns to its normal streaming rate as soon as detail is
    /// dismissed.
    func setInteractionActive(_ isActive: Bool) {
        isInteractionActive = isActive
        requestHighestPriorityWork(forceDownloads: isActive)
    }

    private func consumeQueryNotification(_ notification: Notification) {
        guard isRunning, let query else { return }
        InstalledLaunchPerformanceProbe.shared.markStartupPhase(
            .firstMetadataResult
        )
        if notification.name == .NSMetadataQueryDidFinishGathering {
            query.disableUpdates()
            let items = query.results.compactMap { $0 as? NSMetadataItem }
            if !isSuspended { query.enableUpdates() }
            hasGatheredMetadata = true
            enqueueMetadataItems(items)
            return
        }

        let added = metadataItems(
            from: notification.userInfo?[NSMetadataQueryUpdateAddedItemsKey]
        )
        let changed = metadataItems(
            from: notification.userInfo?[NSMetadataQueryUpdateChangedItemsKey]
        )
        let removed = metadataItems(
            from: notification.userInfo?[NSMetadataQueryUpdateRemovedItemsKey]
        )
        // Removals are few and cheap (no attribute beyond the URL), so they
        // skip the sliced queue. An earlier change of the same item still
        // waiting in that queue must not re-list the removed file.
        for item in removed {
            let identifier = ObjectIdentifier(item)
            if pendingMetadataItemIDs.contains(identifier) {
                removedPendingMetadataItemIDs.insert(identifier)
            }
            consumeRemovedMetadataItem(item)
        }
        enqueueMetadataItems(added + changed)
    }

    /// The query has gathered its initial results and consumed them, so a
    /// pair it does not list is really not in this root right now.
    private var isMetadataInventoryComplete: Bool {
        hasGatheredMetadata && metadataConsumptionTask == nil
    }

    private func metadataItems(from value: Any?) -> [NSMetadataItem] {
        if let items = value as? [NSMetadataItem] {
            return items
        }
        return (value as? [Any])?.compactMap { $0 as? NSMetadataItem } ?? []
    }

    private func enqueueMetadataItems(_ items: [NSMetadataItem]) {
        guard isRunning, !items.isEmpty else { return }
        for item in items {
            let identifier = ObjectIdentifier(item)
            guard pendingMetadataItemIDs.insert(identifier).inserted else {
                continue
            }
            pendingMetadataItems.append(item)
        }
        scheduleMetadataConsumption()
    }

    /// NSMetadataQuery can publish thousands of results at once. Reading all
    /// attributes in its main-queue notification blocks List gesture frames.
    /// Consume a small slice per actor turn and use update deltas thereafter.
    private func scheduleMetadataConsumption() {
        guard isRunning, metadataConsumptionTask == nil else { return }
        metadataConsumptionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while !Task.isCancelled,
                  self.isRunning,
                  self.pendingMetadataItemIndex < self.pendingMetadataItems.count {
                let sliceSize = self.isInteractionActive ? 6 : 16
                let end = min(
                    self.pendingMetadataItemIndex + sliceSize,
                    self.pendingMetadataItems.count
                )
                let batch = self.pendingMetadataItems[
                    self.pendingMetadataItemIndex..<end
                ]
                self.pendingMetadataItemIndex = end
                for item in batch {
                    let identifier = ObjectIdentifier(item)
                    if self.removedPendingMetadataItemIDs.remove(identifier) == nil {
                        self.consumeMetadataItem(item)
                    }
                    self.pendingMetadataItemIDs.remove(identifier)
                }
                self.scheduleCatalogRead()
                self.requestHighestPriorityWork()
                if self.isInteractionActive {
                    // `Task.yield()` can immediately win the executor again
                    // hundreds of times for a large journal. Leave a real
                    // frame-sized gap so UIKit's pan recognizer and SwiftUI
                    // layout always get scheduled during initial discovery.
                    try? await Task.sleep(nanoseconds: 16_000_000)
                } else {
                    await Task.yield()
                }
            }
            self.pendingMetadataItems.removeAll(keepingCapacity: true)
            self.pendingMetadataItemIDs.removeAll(keepingCapacity: true)
            self.removedPendingMetadataItemIDs.removeAll()
            self.pendingMetadataItemIndex = 0
            self.metadataConsumptionTask = nil
        }
    }

    private func consumeMetadataItem(_ item: NSMetadataItem) {
        guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
              contains(url) else { return }
        if url.lastPathComponent == JournalTimelineCatalogStore.filename {
            requestDownload(at: url)
            scheduleCatalogRead(rerunIfBusy: true)
            return
        }
        if url.lastPathComponent == journalStore.entriesIndexURL().lastPathComponent
            || url.lastPathComponent
                == journalStore.trashedEntriesIndexURL().lastPathComponent {
            requestDownload(at: url)
            scheduleInventoryRead(force: true)
            return
        }
        if url.path.contains(
            "/.localjournal/offline-drafts/v1/publishers/"
        ), url.pathExtension == "json" {
            requestDownload(at: url)
            handler?(.offlineDraftsChanged)
            return
        }
        if let rootFile = rootFile(for: url) {
            consumeRootFileObservation(
                Self.fileObservation(of: item),
                file: rootFile,
                url: url
            )
            return
        }
        guard url.path.contains("/entries/"),
              url.pathExtension == "md" || url.pathExtension == "json",
              let locator = try? StorageLocator(
                legacyStorageBasename: url.deletingPathExtension().lastPathComponent
              )
        else { return }
        let storageID = locator.storageBasename
        locatorsByStorageID[storageID] = locator
        let half: JournalEntryPairHalf
        if url.pathExtension == "md" {
            observedMarkdownStorageIDs.insert(storageID)
            half = .markdown
        } else {
            observedSidecarStorageIDs.insert(storageID)
            half = .sidecar
        }
        // Any real change (new bytes, a finished download) clears the
        // pair's retry backoff so it is read on the next pump, not after the
        // backoff and a maintenance tick.
        let observation = Self.fileObservation(of: item)
        switch ledger.observe(
            observation,
            half: half,
            storageID: storageID,
            now: Date()
        ) {
        case .refresh:
            // A shown entry changed elsewhere: fetch its newest version.
            if observation.availability != .current {
                requestPairDownload(locator, force: true)
            }
        case .retryNow:
            // Only a newer version of a local copy jumps the queue. A plain
            // not-downloaded pair waits for the bounded download frontier.
            if observation.availability == .staleLocalCopy {
                requestPairDownload(locator, force: true)
            }
        case .none, .vanished:
            break
        }
    }

    private func consumeRemovedMetadataItem(_ item: NSMetadataItem) {
        guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
              contains(url),
              url.path.contains("/entries/"),
              url.pathExtension == "md" || url.pathExtension == "json",
              let locator = try? StorageLocator(
                legacyStorageBasename: url.deletingPathExtension().lastPathComponent
              )
        else { return }
        let storageID = locator.storageBasename
        let half: JournalEntryPairHalf
        if url.pathExtension == "md" {
            observedMarkdownStorageIDs.remove(storageID)
            half = .markdown
        } else {
            observedSidecarStorageIDs.remove(storageID)
            half = .sidecar
        }
        guard ledger.observe(
            nil,
            half: half,
            storageID: storageID,
            now: Date()
        ) == .vanished else { return }
        pendingRemovalStorageIDs.insert(storageID)
        scheduleRemovalConfirmation()
    }

    /// File Provider can report one atomic save on another device as a
    /// remove and a re-add. Wait briefly, then believe a removal only when
    /// the query still does not list the pair and neither file exists.
    private func scheduleRemovalConfirmation() {
        guard isRunning, removalConfirmationTask == nil else { return }
        removalConfirmationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            // A read in flight settles the pair itself; re-check it later
            // so a read that saw the files just before deletion cannot
            // bring the row back after it was removed.
            let candidates = self.pendingRemovalStorageIDs.filter {
                !self.ledger.hasObservedFile(storageID: $0)
                    && !self.activeReads.contains($0)
            }
            self.pendingRemovalStorageIDs.subtract(candidates)
            self.pendingRemovalStorageIDs = self.pendingRemovalStorageIDs
                .filter { !self.ledger.hasObservedFile(storageID: $0) }
            let rootURL = self.rootURL
            let locators = candidates.compactMap {
                try? StorageLocator(legacyStorageBasename: $0)
            }
            let absent = await Task.detached(priority: .utility) {
                Set(
                    locators
                        .filter {
                            !ICloudEntryHydrationCoordinator.pairFilesExist(
                                locator: $0,
                                rootURL: rootURL
                            )
                        }
                        .map(\.storageBasename)
                )
            }.value
            guard !Task.isCancelled, self.isRunning else { return }
            self.removalConfirmationTask = nil
            var removedShown: Set<String> = []
            for storageID in absent
            where !self.ledger.hasObservedFile(storageID: storageID) {
                if self.hydratedStorageIDs.contains(storageID) {
                    removedShown.insert(storageID)
                }
                self.ledger.markMissing(storageID: storageID, now: Date())
            }
            if !removedShown.isEmpty {
                self.handler?(.removed(removedShown))
            }
            self.publishInventoryProgressIfNeeded(force: true)
            if !self.pendingRemovalStorageIDs.isEmpty {
                self.scheduleRemovalConfirmation()
            }
        }
    }

    private func rootFile(for url: URL) -> ICloudJournalRootFile? {
        guard url.deletingLastPathComponent().standardizedFileURL.path
                == rootURL.path
        else { return nil }
        switch url.lastPathComponent {
        case journalStore.templatesURL().lastPathComponent:
            return .templates
        case journalStore.locationNamesURL().lastPathComponent:
            return .locationNames
        case journalStore.journalLibraryURL().lastPathComponent:
            return .journalLibrary
        default:
            return nil
        }
    }

    /// Templates, place names and journals are read once at attach. Route a
    /// later change from another device to their loaders, but only once its
    /// newest version is local; until then ask File Provider for it.
    private func consumeRootFileObservation(
        _ observation: JournalEntryFileObservation,
        file: ICloudJournalRootFile,
        url: URL
    ) {
        let previous = rootFileObservations.updateValue(
            observation,
            forKey: url.lastPathComponent
        )
        guard previous != observation else { return }
        if observation.availability == .staleLocalCopy
            || observation.availability == .notDownloaded {
            requestDownload(at: url, force: true)
            return
        }
        // The attach-time loader already read the first version seen.
        guard previous != nil else { return }
        handler?(.rootFileChanged(file))
    }

    private static func fileObservation(
        of item: NSMetadataItem
    ) -> JournalEntryFileObservation {
        let status = item.value(
            forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey
        ) as? String
        let availability: JournalEntryFileObservation.Availability
        if status == NSMetadataUbiquitousItemDownloadingStatusCurrent {
            availability = .current
        } else if status == NSMetadataUbiquitousItemDownloadingStatusDownloaded {
            availability = .staleLocalCopy
        } else if status == NSMetadataUbiquitousItemDownloadingStatusNotDownloaded {
            availability = .notDownloaded
        } else {
            availability = .unknown
        }
        return JournalEntryFileObservation(
            contentChangeDate: item.value(
                forAttribute: NSMetadataItemFSContentChangeDateKey
            ) as? Date,
            size: (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?
                .intValue,
            availability: availability
        )
    }

    nonisolated private static func pairFileURLs(
        locator: StorageLocator,
        rootURL: URL
    ) -> [URL] {
        let parts = locator.dateString.split(separator: "-")
        guard parts.count == 3 else { return [] }
        let directory = rootURL
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
        return [
            directory.appendingPathComponent("\(locator.storageBasename).md"),
            directory.appendingPathComponent("\(locator.storageBasename).json"),
        ]
    }

    /// Existence only (stat); never opens or materializes the files.
    nonisolated private static func pairFilesExist(
        locator: StorageLocator,
        rootURL: URL
    ) -> Bool {
        let fileManager = FileManager.default
        for url in pairFileURLs(locator: locator, rootURL: rootURL) {
            if fileManager.fileExists(atPath: url.path) { return true }
            // Older iCloud layouts keep a not-yet-downloaded file as a
            // hidden ".name.icloud" placeholder next to it.
            let placeholder = url.deletingLastPathComponent()
                .appendingPathComponent(".\(url.lastPathComponent).icloud")
            if fileManager.fileExists(atPath: placeholder.path) { return true }
        }
        return false
    }

    private func applyCatalogIfNeeded(_ catalog: JournalTimelineCatalog?) {
        guard isRunning, let catalog else { return }
        catalogStorageIDs = Set(
            (catalog.active + catalog.trash).map(\.entryID)
        )
        guard didPublishCatalogDigest != catalog.payloadDigest else { return }
        didPublishCatalogDigest = catalog.payloadDigest
        for (index, entry) in (catalog.active + catalog.trash).enumerated() {
            locatorsByStorageID[entry.locator.storageBasename] = entry.locator
            priorityByStorageID[entry.locator.storageBasename] = index
            // Another device listed a different revision than the one on
            // screen, so its files changed after they were read here.
            if ledger.noteListedRevision(
                entry.revision,
                storageID: entry.locator.storageBasename
            ) {
                requestPairDownload(entry.locator, force: true)
            }
        }
        handler?(.catalog(catalog))
        publishInventoryProgressIfNeeded(force: true)
        requestHighestPriorityWork()
    }

    private func requestHighestPriorityWork(forceDownloads: Bool = false) {
        let pendingLocators = orderedPendingLocators()
        requestHighestPriorityDownloads(
            force: forceDownloads,
            pendingLocators: pendingLocators
        )
        pumpReads(pendingLocators: pendingLocators)
    }

    private func requestHighestPriorityDownloads(
        force: Bool = false,
        pendingLocators: [StorageLocator]? = nil
    ) {
        let pendingLocators = pendingLocators ?? orderedPendingLocators()
        guard !pendingLocators.isEmpty else { return }
        let now = Date()
        guard force || now >= nextBulkDownloadRequestNotBefore else { return }
        nextBulkDownloadRequestNotBefore = now.addingTimeInterval(2)
        // `orderedPendingLocators` is already admission-limited. Submit only
        // that hot set so File Provider can materialize useful rows first.
        for locator in pendingLocators {
            requestPairDownload(locator)
        }
        requestPrefetchDownloads()
    }

    /// Reads stay on the small frontier, but once the first screen is in
    /// (or its window has passed) ask File Provider for the next pairs too,
    /// so older entries are already local when their turn to be read comes.
    /// Each pair is asked for once.
    private func requestPrefetchDownloads() {
        guard !isUsingInitialAdmissionWindow, !isInteractionActive else {
            return
        }
        let candidates = JournalEntryHydrationOrdering
            .highestPriorityUnhydratedLocators(
                locatorsByStorageID.values,
                limit: prefetchBatchSize,
                eligibleStorageIDs: eligibleStorageIDs,
                hydratedStorageIDs: hydratedStorageIDs
                    .union(prefetchedStorageIDs),
                selectedStorageID: selectedStorageID,
                visibleStorageIDs: visibleStorageIDs,
                priorityByStorageID: priorityByStorageID
            )
        for locator in candidates
        where prefetchedStorageIDs.insert(locator.storageBasename).inserted {
            requestPairDownload(locator)
        }
    }

    private func requestPairDownload(
        _ locator: StorageLocator,
        force: Bool = false
    ) {
        let parts = locator.dateString.split(separator: "-")
        guard parts.count == 3 else { return }
        let directory = rootURL
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
        requestDownload(
            at: rootURL.appendingPathComponent("entries", isDirectory: true),
            force: force
        )
        requestDownload(
            at: directory.deletingLastPathComponent(),
            force: force
        )
        requestDownload(at: directory, force: force)
        requestDownload(
            at: directory.appendingPathComponent("\(locator.storageBasename).md"),
            force: force
        )
        requestDownload(
            at: directory.appendingPathComponent("\(locator.storageBasename).json"),
            force: force
        )
    }

    private func requestDownload(at url: URL, force: Bool = false) {
        let normalizedURL = url.standardizedFileURL
        let path = normalizedURL.path
        let now = Date()
        if !force,
           let lastRequest = lastDownloadRequestAtByPath[path],
           now.timeIntervalSince(lastRequest) < 2 {
            return
        }
        lastDownloadRequestAtByPath[path] = now
        pendingDownloadURLsByPath[path] = normalizedURL
        scheduleDownloadFlush()
    }

    /// File Provider calls can briefly block even though the actual transfer
    /// is asynchronous. Coalesce them for one run-loop turn, then submit the
    /// batch away from the main actor so scrolling never waits behind them.
    private func scheduleDownloadFlush() {
        guard isRunning, downloadFlushTask == nil else { return }
        downloadFlushTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.isRunning else { return }
            let urls = Array(self.pendingDownloadURLsByPath.values)
            self.pendingDownloadURLsByPath.removeAll(keepingCapacity: true)
            self.downloadFlushTask = nil
            guard !urls.isEmpty else { return }
            Task.detached(priority: .utility) {
                let fileManager = FileManager.default
                for url in urls {
                    try? fileManager.startDownloadingUbiquitousItem(at: url)
                }
            }
            if !self.pendingDownloadURLsByPath.isEmpty {
                self.scheduleDownloadFlush()
            }
        }
    }

    private func pumpReads(pendingLocators: [StorageLocator]? = nil) {
        guard isRunning else { return }
        let available = max(readConcurrencyLimit - activeReads.count, 0)
        guard available > 0 else { return }
        let pendingLocators = pendingLocators ?? orderedPendingLocators()
        for locator in pendingLocators.prefix(available) {
            let storageID = locator.storageBasename
            activeReads.insert(storageID)
            ledger.beginRead(storageID: storageID)
            let persistence = persistence
            let rootURL = rootURL
            let readTask = Task.detached(priority: .userInitiated) {
                do {
                    return ICloudTargetedReadResult.entry(
                        try persistence.entry(locator: locator)
                    )
                } catch {
                    return ICloudTargetedReadResult.unavailable(
                        filesPresent: ICloudEntryHydrationCoordinator
                            .pairFilesExist(locator: locator, rootURL: rootURL)
                    )
                }
            }
            Task { @MainActor [weak self] in
                self?.completeRead(
                    storageID: storageID,
                    result: await readTask.value
                )
            }
        }
    }

    private func completeRead(
        storageID: String,
        result: ICloudTargetedReadResult
    ) {
        guard isRunning else { return }
        activeReads.remove(storageID)
        switch result {
        case .entry(let entry):
            let wasShown = hydratedStorageIDs.contains(storageID)
            if ledger.completeRead(
                storageID: storageID,
                revision: entry.legacyRevision
            ) == .publish {
                if wasShown {
                    pendingRereadFlushStorageIDs.insert(storageID)
                }
                enqueueHydratedEntry(entry)
            }
            // Otherwise the files changed while they were read (or this
            // device saved the entry meanwhile): keep what is shown and read
            // the pair again.
        case .unavailable(let filesPresent):
            let completion = ledger.failRead(
                storageID: storageID,
                filesPresent: filesPresent,
                metadataComplete: isMetadataInventoryComplete,
                now: Date(),
                isBootstrap: isUsingInitialAdmissionWindow
            )
            switch completion {
            case .gaveUpMissing:
                // Nothing to download. It no longer counts as loading.
                publishInventoryProgressIfNeeded(force: true)
            case .gaveUpUnreadable, .keptPrevious:
                publishInventoryProgressIfNeeded(force: true)
                if let locator = locatorsByStorageID[storageID] {
                    requestPairDownload(locator)
                }
            case .retry, .publish, .discard:
                if let locator = locatorsByStorageID[storageID] {
                    requestPairDownload(locator)
                }
            }
        }
        requestHighestPriorityWork()
    }

    private func enqueueHydratedEntry(_ entry: VersionedEntry) {
        pendingHydratedEntriesByStorageID[entry.locator.storageBasename] = entry
        let batchLimit = isInteractionActive ? 12 : 6
        if pendingHydratedEntriesByStorageID.count >= batchLimit {
            flushHydratedEntries()
            return
        }
        guard entryEventFlushTask == nil else { return }
        entryEventFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let delay: UInt64 = self.isInteractionActive
                ? 120_000_000
                : 33_000_000
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            self.flushHydratedEntries()
        }
    }

    private func flushHydratedEntries() {
        entryEventFlushTask?.cancel()
        entryEventFlushTask = nil
        guard !pendingHydratedEntriesByStorageID.isEmpty else { return }
        let entries = pendingHydratedEntriesByStorageID.values.sorted {
            $0.locator.storageBasename > $1.locator.storageBasename
        }
        pendingHydratedEntriesByStorageID.removeAll(keepingCapacity: true)
        pendingRereadFlushStorageIDs.removeAll(keepingCapacity: true)
        handler?(.entries(entries))
        publishInventoryProgressIfNeeded(force: true)
    }

    private func orderedPendingLocators() -> [StorageLocator] {
        let now = Date()
        // Compute the potentially large set union/intersection once for this
        // ordering pass. Re-evaluating `eligibleStorageIDs` inside the filter
        // turns a 10,000-entry journal into quadratic main-actor work.
        let eligible = eligibleStorageIDs
        let temporarilyBlockedStorageIDs = ledger.blockedStorageIDs(now: now)
        let unavailableStorageIDs = activeReads.union(
            temporarilyBlockedStorageIDs
        )
        // A shown pair whose files changed is due for reading again, while
        // it keeps counting as shown for progress.
        let settledStorageIDs = ledger.refreshStorageIDs.isEmpty
            ? hydratedStorageIDs
            : hydratedStorageIDs.subtracting(ledger.refreshStorageIDs)
        // During the initial five-second window, a missing first-screen pair
        // intentionally holds its place so File Provider work does not fan out
        // across the whole journal. After that bounded bootstrap window,
        // exclude active/backed-off rows before selecting the frontier; doing
        // it afterwards can leave every returned row blocked and permanently
        // starve all lower-priority entries.
        let orderingExclusions = isUsingInitialAdmissionWindow
            ? settledStorageIDs
            : settledStorageIDs.union(unavailableStorageIDs)
        let frontierLimit = isUsingInitialAdmissionWindow
            ? admissionWindowSize
            : max(admissionWindowSize - activeReads.count, 0)
        let orderedUnhydrated = JournalEntryHydrationOrdering
            .highestPriorityUnhydratedLocators(
                locatorsByStorageID.values,
                limit: frontierLimit,
                eligibleStorageIDs: eligible,
                hydratedStorageIDs: orderingExclusions,
                selectedStorageID: selectedStorageID,
                visibleStorageIDs: visibleStorageIDs,
                priorityByStorageID: priorityByStorageID
            )
        return orderedUnhydrated.filter {
            !activeReads.contains($0.storageBasename)
                && !temporarilyBlockedStorageIDs.contains($0.storageBasename)
        }
    }

    private var isUsingInitialAdmissionWindow: Bool {
        hydratedStorageIDs.count < initialAdmissionWindowSize
            && Date().timeIntervalSince(hydrationStartedAt)
                < initialAdmissionDuration
    }

    private var admissionWindowSize: Int {
        if isInteractionActive {
            return min(initialAdmissionWindowSize, 4)
        }
        return isUsingInitialAdmissionWindow
            ? initialAdmissionWindowSize
            : max(12, maximumConcurrentReads * 2)
    }

    private var readConcurrencyLimit: Int {
        if isInteractionActive { return 2 }
        return min(
            maximumConcurrentReads,
            isUsingInitialAdmissionWindow ? 4 : 6
        )
    }

    private func resetHydrationState() {
        locatorsByStorageID.removeAll()
        priorityByStorageID.removeAll()
        activeReads.removeAll()
        ledger.reset()
        visibleStorageIDs.removeAll()
        observedMarkdownStorageIDs.removeAll()
        observedSidecarStorageIDs.removeAll()
        admittedStorageIDs.removeAll()
        prefetchedStorageIDs.removeAll()
        rootFileObservations.removeAll()
        pendingRemovalStorageIDs.removeAll()
        hasGatheredMetadata = false
        isInventoryRereadRequested = false
        isCatalogRereadRequested = false
        catalogStorageIDs = nil
        didPublishCatalogDigest = nil
        lastPublishedInventoryTotal = nil
        selectedStorageID = nil
        pendingDownloadURLsByPath.removeAll()
        pendingHydratedEntriesByStorageID.removeAll()
        pendingRereadFlushStorageIDs.removeAll()
        pendingMetadataItems.removeAll()
        pendingMetadataItemIDs.removeAll()
        removedPendingMetadataItemIDs.removeAll()
        pendingMetadataItemIndex = 0
        lastDownloadRequestAtByPath.removeAll()
        lastAppliedInventory = nil
        nextInventoryReadNotBefore = .distantPast
        nextBulkDownloadRequestNotBefore = .distantPast
        hydrationStartedAt = Date()
    }

    private func contains(_ url: URL) -> Bool {
        let rootPath = rootURL.standardizedFileURL.path
        let candidatePath = url.standardizedFileURL.path
        return candidatePath == rootPath
            || candidatePath.hasPrefix(rootPath + "/")
    }

    private func scheduleInventoryRead(force: Bool = false) {
        let now = Date()
        guard isRunning else { return }
        guard inventoryReadTask == nil else {
            // An index change seen mid-read runs right after it instead of
            // waiting for the next maintenance tick.
            if force { isInventoryRereadRequested = true }
            return
        }
        guard force || now >= nextInventoryReadNotBefore else { return }
        let hasKnownInventory = lastAppliedInventory.map {
            $0.activeStorageIDs != nil || $0.trashedStorageIDs != nil
        } ?? false
        nextInventoryReadNotBefore = now.addingTimeInterval(
            hasKnownInventory ? 5 : 0.25
        )
        let store = journalStore
        let readTask = Task.detached(priority: .userInitiated) {
            ICloudEntryIndexInventory(
                activeStorageIDs: try? store.loadActiveEntryIndexStorageIDs(),
                trashedStorageIDs: try? store.loadTrashedEntryIndexStorageIDs()
            )
        }
        inventoryReadTask = Task { @MainActor [weak self] in
            let inventory = await readTask.value
            guard let self else { return }
            self.inventoryReadTask = nil
            self.applyInventory(inventory)
            if self.isInventoryRereadRequested {
                self.isInventoryRereadRequested = false
                self.scheduleInventoryRead(force: true)
            }
        }
    }

    private func scheduleCatalogRead(rerunIfBusy: Bool = false) {
        guard isRunning else { return }
        guard catalogReadTask == nil else {
            if rerunIfBusy { isCatalogRereadRequested = true }
            return
        }
        let store = catalogStore
        let readTask = Task.detached(priority: .utility) { () -> JournalTimelineCatalog? in
            do {
                return try store.load()
            } catch {
                return nil
            }
        }
        catalogReadTask = Task { @MainActor [weak self] in
            let catalog = await readTask.value
            guard let self else { return }
            self.catalogReadTask = nil
            self.applyCatalogIfNeeded(catalog)
            if self.isCatalogRereadRequested {
                self.isCatalogRereadRequested = false
                self.scheduleCatalogRead()
            }
        }
    }

    private func applyInventory(_ inventory: ICloudEntryIndexInventory) {
        guard isRunning else { return }
        guard lastAppliedInventory != inventory else { return }
        lastAppliedInventory = inventory
        let orderedStorageIDs = (inventory.activeStorageIDs ?? [])
            + (inventory.trashedStorageIDs ?? [])
        for (index, storageID) in orderedStorageIDs.enumerated() {
            guard let locator = try? StorageLocator(
                legacyStorageBasename: storageID
            ) else { continue }
            locatorsByStorageID[storageID] = locator
            priorityByStorageID[storageID] = min(
                priorityByStorageID[storageID] ?? .max,
                index
            )
        }
        if inventory.activeStorageIDs != nil || inventory.trashedStorageIDs != nil {
            handler?(
                .inventory(
                    ICloudEntryInventorySnapshot(
                        activeStorageIDs: inventory.activeStorageIDs,
                        trashedStorageIDs: inventory.trashedStorageIDs
                    )
                )
            )
        }
        publishInventoryProgressIfNeeded()
        requestHighestPriorityWork()
    }

    private func publishInventoryProgressIfNeeded(force: Bool = false) {
        let progressStorageIDs = Set(locatorsByStorageID.keys)
            .intersection(eligibleStorageIDs)
        let total = progressStorageIDs.count
        guard total > 0,
              force || lastPublishedInventoryTotal != total
        else { return }
        lastPublishedInventoryTotal = total
        handler?(
            .progress(
                ICloudEntryHydrationProgress(
                    completed: hydratedStorageIDs.intersection(
                        progressStorageIDs
                    ).count,
                    total: total,
                    unreadable: ledger.unreadableStorageIDs.intersection(
                        progressStorageIDs
                    ).count,
                    missingStorageIDs: ledger.missingStorageIDs.intersection(
                        progressStorageIDs
                    )
                )
            )
        )
    }

    private func runMaintenanceLoop() async {
        var iteration = 0
        while !Task.isCancelled, isRunning {
            scheduleInventoryRead()
            if didPublishCatalogDigest == nil || iteration % 8 == 0 {
                scheduleCatalogRead()
            }
            requestHighestPriorityWork()

            let eligible = eligibleStorageIDs
                .intersection(Set(locatorsByStorageID.keys))
            // Given-up pairs are retried on their own slow schedule and do
            // not keep the loop at its fast cadence.
            let settled = hydratedStorageIDs
                .union(ledger.unreadableStorageIDs)
                .union(ledger.missingStorageIDs)
            let hasPendingEntries = settled
                .intersection(eligible).count < eligible.count
                || !ledger.refreshStorageIDs.isEmpty
            let delayNanoseconds: UInt64
            if locatorsByStorageID.isEmpty {
                delayNanoseconds = iteration < 24
                    ? 250_000_000
                    : 2_000_000_000
            } else if hasPendingEntries && isUsingInitialAdmissionWindow {
                delayNanoseconds = 250_000_000
            } else if hasPendingEntries && hydratedStorageIDs.count < 20 {
                delayNanoseconds = 1_000_000_000
            } else if hasPendingEntries {
                delayNanoseconds = 5_000_000_000
            } else {
                delayNanoseconds = 15_000_000_000
            }
            iteration += 1
            try? await Task.sleep(nanoseconds: delayNanoseconds)
        }
    }

    private var eligibleStorageIDs: Set<String> {
        let discoveredCompletePairs = observedMarkdownStorageIDs
            .intersection(observedSidecarStorageIDs)
        guard let catalogStorageIDs else {
            return Set(locatorsByStorageID.keys)
        }
        return catalogStorageIDs
            .union(discoveredCompletePairs)
            .union(admittedStorageIDs)
    }
}
