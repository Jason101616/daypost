import Foundation
import LocalJournalCore

#if os(macOS)
import Darwin
#endif

enum CoreCheckFailure: Error, CustomStringConvertible {
    case failed(String)

    var description: String {
        switch self {
        case .failed(let message):
            return message
        }
    }
}

func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else {
        throw CoreCheckFailure.failed(message)
    }
}

func day(_ year: Int, _ month: Int, _ day: Int) throws -> Date {
    let calendar = Calendar.current
    let components = DateComponents(
        calendar: calendar,
        timeZone: calendar.timeZone,
        year: year,
        month: month,
        day: day,
        hour: 12
    )
    guard let date = components.date else {
        throw CoreCheckFailure.failed("Could not construct date \(year)-\(month)-\(day)")
    }
    return date
}

func mediaRef(_ key: String, type: JournalMediaType, filename: String) -> MediaRef {
    MediaRef(
        globalKey: "test:\(key)",
        localIdentifier: key,
        creationDate: Date(timeIntervalSince1970: 1_780_000_000),
        mediaType: type,
        filename: filename,
        pixelWidth: 4_000,
        pixelHeight: 3_000,
        availabilityStatus: .localOriginal
    )
}

func stableKeys(_ refs: [MediaRef]) -> [String] {
    refs.map(\.stableKey).sorted()
}

func makeStore() throws -> (JournalStore, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LocalJournalCoreChecks-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (JournalStore(rootURL: root, deviceName: "Core Check Device"), root)
}

func makeICloudLikeStore(fileManager: FileManager = .default) throws -> (JournalStore, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("LocalJournalCoreChecks-\(UUID().uuidString)", isDirectory: true)
        .appendingPathComponent(JournalStore.iCloudMobileDocumentsDirectoryName(for: JournalStore.iCloudContainerIdentifier), isDirectory: true)
        .appendingPathComponent("Documents", isDirectory: true)
        .appendingPathComponent("LocalJournal", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (JournalStore(rootURL: root, fileManager: fileManager, deviceName: "Core Check Device"), root)
}

final class CoreCheckAsyncResultBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: T?

    func set(_ value: T) {
        lock.withLock {
            storedValue = value
        }
    }

    func get() -> T? {
        lock.withLock {
            storedValue
        }
    }
}

func waitForAsync<T>(_ operation: @escaping @Sendable () async -> T) -> T {
    let box = CoreCheckAsyncResultBox<T>()
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let value = await operation()
        box.set(value)
        semaphore.signal()
    }
    semaphore.wait()
    return box.get()!
}

/// Read-only, content-free audit for comparing one production journal root
/// across devices during supervised release acceptance.
func runProductionBranchAuditIfRequested() throws -> Bool {
    let arguments = ProcessInfo.processInfo.arguments
    guard let flagIndex = arguments.firstIndex(of: "--audit-production-root") else {
        return false
    }
    guard arguments.indices.contains(flagIndex + 1) else {
        throw CoreCheckFailure.failed("missing-production-root")
    }
    let root = URL(fileURLWithPath: arguments[flagIndex + 1], isDirectory: true)
    let result: Result<JournalEntryBranchSnapshot, Error> = waitForAsync {
        do {
            let composition = try JournalRepositoryComposition.production(
                journalRootURL: root
            )
            let snapshot = try await composition
                .makeReadOnlyRepository()
                .branchSnapshot()
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }
    let branches = try result.get()
    print("LOCALJOURNAL_BRANCH_AUDIT_BEGIN")
    print("events=\(branches.events.count)")
    print("heads=\(branches.heads.count)")
    print("conflicts=\(branches.conflicts.count)")
    print("incompleteOperations=\(branches.incompleteOperationIDs.count)")
    print("projectionReceipts=\(branches.projectionReceipts.count)")
    print("canonicalDivergences=\(branches.canonicalDivergences.count)")
    for (index, divergence) in branches.canonicalDivergences.enumerated() {
        print([
            "divergence=\(index + 1)",
            divergence.locator.dateString,
            divergence.locator.storageBasename,
            divergence.artifact.rawValue,
            divergence.expectation.rawValue,
            divergence.kind.rawValue,
            String(divergence.authoritativeEventHash.prefix(12)),
        ].joined(separator: "|"))
    }
    print("LOCALJOURNAL_BRANCH_AUDIT_END")
    return true
}

final class EntriesDirectoryFailingFileManager: FileManager, @unchecked Sendable {
    override func contentsOfDirectory(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        if url.lastPathComponent == "entries" {
            throw NSError(
                domain: NSCocoaErrorDomain,
                code: 257,
                userInfo: [NSFilePathErrorKey: url.path]
            )
        }
        return try super.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: keys,
            options: mask
        )
    }
}

func verifyNonBlockingTimeoutDoesNotWaitForBlockedResolver() throws {
    let startedAt = Date()
    let result: String? = waitForAsync {
        await NonBlockingTimeout.value(timeoutSeconds: 0.15) {
            Thread.sleep(forTimeInterval: 2)
            return "late iCloud root"
        }
    }
    let elapsed = Date().timeIntervalSince(startedAt)

    try check(result == nil, "Timeout returned blocked resolver value: \(String(describing: result))")
    try check(
        elapsed < 1,
        "Timeout waited for the blocked resolver instead of returning promptly: \(elapsed)s"
    )
}

func verifyMoveDatePreservesSourceMediaWithoutMergingTargetDayMedia() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let sourceDate = try day(2026, 6, 17)
    let targetDate = try day(2026, 6, 20)
    let sourceRefs = [
        mediaRef("source-photo", type: .photo, filename: "source-photo.heic"),
        mediaRef("source-video", type: .video, filename: "source-video.mov"),
    ]
    let targetRefs = [
        mediaRef("target-photo", type: .photo, filename: "target-photo.heic"),
    ]

    let existingTarget = try store.createEntry(
        on: targetDate,
        title: "Existing target",
        body: "Target body",
        mediaRefs: targetRefs
    )
    let source = try store.createEntry(
        on: sourceDate,
        title: "Source day",
        body: "Source body",
        mediaRefs: sourceRefs
    )

    let moved = try store.moveEntry(id: source.id, to: targetDate)
    let reloadedExistingTarget = try store.loadEntry(id: existingTarget.id)
    let reloadedSource = try store.loadEntry(id: source.id)

    try check(moved.dateString == "2026-06-20", "Moved entry date was \(moved.dateString)")
    try check(moved.id != existingTarget.id, "Move date overwrote the existing target-day entry")
    try check(
        stableKeys(moved.sidecar.mediaRefs) == stableKeys(sourceRefs),
        "Moved entry media refs changed during move date"
    )
    try check(
        stableKeys(moved.sidecar.pinnedMedia) == stableKeys(sourceRefs),
        "Moved entry pinned media changed during move date"
    )
    try check(
        stableKeys(reloadedExistingTarget.sidecar.mediaRefs) == stableKeys(targetRefs),
        "Existing target-day media refs were changed during move date"
    )
    try check(!reloadedSource.hasUserVisibleContent, "Original source entry still has visible content after move")
}

func verifySameDayEntryOrderDoesNotChangeAfterSave() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let date = try day(2026, 6, 28)
    let first = try store.createEntry(on: date, title: "First", body: "First body")
    let second = try store.createEntry(on: date, title: "Second", body: "Second body")
    let orderBeforeSave = try store.loadEntries().map(\.id)

    try check(Set(orderBeforeSave) == Set([first.id, second.id]), "Same-day fixture did not load both entries")

    var updatedFirst = try store.loadEntry(id: first.id)
    updatedFirst.sidecar.title = "First edited later"
    updatedFirst.body = "First body\n\nEdited"
    try store.save(updatedFirst)

    let orderAfterSave = try store.loadEntries().map(\.id)
    try check(orderAfterSave == orderBeforeSave, "Same-day entry order changed after save")
}

func verifySidecarUsesExpectedTopLevelSchema() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let entry = try store.createEntry(
        on: try day(2026, 6, 30),
        title: "Schema check",
        body: "Plain journal entry",
        mediaRefs: [mediaRef("local-photo", type: .photo, filename: "local-photo.heic")]
    )
    let sidecarData = try Data(contentsOf: store.sidecarURL(for: entry))
    guard let object = try JSONSerialization.jsonObject(with: sidecarData) as? [String: Any] else {
        throw CoreCheckFailure.failed("Sidecar JSON did not decode as a dictionary")
    }

    let allowedKeys: Set<String> = [
        "schemaVersion",
        "entryID",
        "date",
        "title",
        "isStarred",
        "pinnedMedia",
        "hiddenMedia",
        "mediaRefs",
        "isTrashed",
        "lastEditedDevice",
        "updatedAt",
    ]
    let actualKeys = Set(object.keys)

    try check(
        actualKeys.isSubset(of: allowedKeys),
        "Sidecar persisted unexpected top-level keys: \(actualKeys.subtracting(allowedKeys).sorted())"
    )
    try check(
        allowedKeys.subtracting(actualKeys).isEmpty,
        "Sidecar is missing expected top-level keys: \(allowedKeys.subtracting(actualKeys).sorted())"
    )
}

func verifyICloudDuplicateSidecarNamesAreIgnored() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let entry = try store.createEntry(
        on: try day(2026, 6, 30),
        title: "Canonical sync entry",
        body: "Only the canonical entry file should load."
    )
    let canonicalSidecarURL = store.sidecarURL(for: entry)
    let duplicateSidecarURL = canonicalSidecarURL
        .deletingLastPathComponent()
        .appendingPathComponent("2026-06-30.json 2.json")
    try FileManager.default.copyItem(at: canonicalSidecarURL, to: duplicateSidecarURL)
    try? FileManager.default.removeItem(at: store.entriesIndexURL())

    let loaded = try store.loadEntries()
    try check(
        loaded.map(\.entryID) == [entry.entryID],
        "iCloud duplicate sidecar filename should not load as a second entry: \(loaded.map(\.entryID))"
    )
}

func verifyStaleEntryIndexDoesNotHideSyncedFiles() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let visibleDates = [
        try day(2026, 6, 30),
        try day(2026, 6, 29),
        try day(2026, 6, 12),
    ]
    for date in visibleDates {
        _ = try store.createEntry(
            on: date,
            title: DateFormatting.dayString(from: date),
            body: "Entry should remain visible even if the index is stale."
        )
    }

    let staleIndex = """
    {
      "dates" : [
        "2026-06-30"
      ]
    }
    """
    try staleIndex.data(using: .utf8)?.write(to: store.entriesIndexURL(), options: .atomic)

    let loadedEntryIDs = try store.loadEntries().map(\.entryID).sorted()
    try check(
        loadedEntryIDs == ["2026-06-12", "2026-06-29", "2026-06-30"],
        "Stale entries-index hid synced files on disk: \(loadedEntryIDs)"
    )

    let indexAfterReadData = try Data(contentsOf: store.entriesIndexURL())
    let indexAfterRead = try JSONDecoder().decode(
        [String: [String]].self,
        from: indexAfterReadData
    )
    let indexedIDsAfterRead = indexAfterRead["dates"] ?? []
    try check(
        indexedIDsAfterRead == ["2026-06-30"],
        "Read-only load unexpectedly rewrote stale entries-index: \(indexedIDsAfterRead)"
    )
}

func verifyStaleTrashIndexDoesNotHideSyncedTrashFiles() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let trashDates = [
        try day(2026, 6, 22),
        try day(2026, 6, 25),
        try day(2026, 6, 28),
    ]
    var trashedIDs: [String] = []
    for date in trashDates {
        let entry = try store.createEntry(
            on: date,
            title: "Trash \(DateFormatting.dayString(from: date))",
            body: "Trash entry should remain visible even if the trash index is stale."
        )
        let trashed = try store.moveToTrash(id: entry.entryID)
        trashedIDs.append(trashed.entryID)
    }

    let staleTrashIndex = """
    {
      "dates" : [
        "\(trashedIDs[0])"
      ]
    }
    """
    try staleTrashIndex.data(using: .utf8)?.write(to: store.trashedEntriesIndexURL(), options: .atomic)

    let loadedTrashIDs = try store.loadTrashEntries().map(\.entryID).sorted()
    try check(
        loadedTrashIDs == trashedIDs.sorted(),
        "Stale trash index hid synced trash files on disk: \(loadedTrashIDs)"
    )

    let indexAfterReadData = try Data(contentsOf: store.trashedEntriesIndexURL())
    let indexAfterRead = try JSONDecoder().decode(
        [String: [String]].self,
        from: indexAfterReadData
    )
    let indexedIDsAfterRead = indexAfterRead["dates"] ?? []
    try check(
        indexedIDsAfterRead == [trashedIDs[0]],
        "Read-only load unexpectedly rewrote stale trash index: \(indexedIDsAfterRead)"
    )
}

func verifyICloudIndexLoadsWhenEntriesDirectoryCannotBeEnumerated() throws {
    let (setupStore, root) = try makeICloudLikeStore()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let entry = try setupStore.createEntry(
        on: try day(2026, 7, 4),
        title: "Indexed entry",
        body: "This entry should load even while iCloud denies entries directory enumeration."
    )

    let failingStore = JournalStore(
        rootURL: root,
        fileManager: EntriesDirectoryFailingFileManager(),
        deviceName: "Core Check Device"
    )
    let loaded = try failingStore.loadEntries()
    try check(
        loaded.map(\.entryID) == [entry.entryID],
        "iCloud index entry did not load when entries directory enumeration failed: \(loaded.map(\.entryID))"
    )

    let indexData = try Data(contentsOf: setupStore.entriesIndexURL())
    let index = try JSONDecoder().decode([String: [String]].self, from: indexData)
    try check(
        index["dates"] == [entry.entryID],
        "Directory enumeration failure unexpectedly repaired/changed the entries index: \(index)"
    )
}

func verifyICloudDirectoryAccessIssueDoesNotClearIndex() throws {
    let (setupStore, root) = try makeICloudLikeStore()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let index = """
    {
      "dates" : [
        "2026-07-04"
      ]
    }
    """
    try index.data(using: .utf8)?.write(to: setupStore.entriesIndexURL(), options: .atomic)

    let failingStore = JournalStore(
        rootURL: root,
        fileManager: EntriesDirectoryFailingFileManager(),
        deviceName: "Core Check Device"
    )
    let loaded = try failingStore.loadEntries()
    try check(loaded.isEmpty, "Unavailable iCloud files should not create placeholder entries: \(loaded)")

    let indexData = try Data(contentsOf: setupStore.entriesIndexURL())
    let decodedIndex = try JSONDecoder().decode([String: [String]].self, from: indexData)
    try check(
        decodedIndex["dates"] == ["2026-07-04"],
        "Directory access issue cleared the entries index: \(decodedIndex)"
    )
}

func verifyStartupLoaderKeepsEntriesWhenAccessoryFilesFail() throws {
    let (store, root) = try makeICloudLikeStore()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let entry = try store.createEntry(
        on: try day(2026, 7, 4),
        title: "Readable entry",
        body: "The main journal list should load even if accessory JSON is unavailable."
    )
    try "{ not valid template json".write(to: store.templatesURL(), atomically: true, encoding: .utf8)
    try "{ not valid location json".write(to: store.locationNamesURL(), atomically: true, encoding: .utf8)

    let snapshot = try JournalStartupLoader.load(from: store)
    try check(
        snapshot.activeEntries.map(\.entryID) == [entry.entryID],
        "Startup loader hid readable entries when accessory files failed: \(snapshot.activeEntries.map(\.entryID))"
    )
    try check(snapshot.trashEntries.isEmpty, "Startup loader created unexpected trash entries")
    try check(snapshot.templates.isEmpty, "Invalid templates should fall back to an empty list")
    try check(snapshot.locationNames.isEmpty, "Invalid location names should fall back to an empty list")
    try check(
        snapshot.accessoryLoadWarnings.count == 2,
        "Startup loader should report accessory warnings without failing entries: \(snapshot.accessoryLoadWarnings)"
    )
}

func verifyEntryCollectionLoaderIgnoresAccessoryFiles() throws {
    let (store, root) = try makeICloudLikeStore()
    defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()) }

    let entry = try store.createEntry(
        on: try day(2026, 7, 5),
        title: "UI startup entry",
        body: "The mobile UI startup list should not depend on accessory JSON."
    )
    try "{ not valid template json".write(to: store.templatesURL(), atomically: true, encoding: .utf8)
    try "{ not valid location json".write(to: store.locationNamesURL(), atomically: true, encoding: .utf8)

    let collections = try JournalEntryCollectionLoader.load(from: store)
    try check(
        collections.active.map(\.entryID) == [entry.entryID],
        "Entry collection loader touched accessory files and hid readable entries: \(collections.active.map(\.entryID))"
    )
    try check(collections.trash.isEmpty, "Entry collection loader returned unexpected trash entries")
}

func verifyBatchTrashRestoreAndPermanentDeleteLifecycle() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let first = try store.createEntry(
        on: try day(2026, 6, 12),
        title: "Batch first",
        body: "First batch entry"
    )
    let second = try store.createEntry(
        on: try day(2026, 6, 13),
        title: "Batch second",
        body: "Second batch entry"
    )
    let untouched = try store.createEntry(
        on: try day(2026, 6, 14),
        title: "Batch untouched",
        body: "Untouched active entry"
    )

    let trashed = try store.moveToTrash(ids: [first.entryID, second.entryID])
    try check(
        Set(trashed.map(\.entryID)) == Set([first.entryID, second.entryID]),
        "Batch move to trash returned wrong entries: \(trashed.map(\.entryID))"
    )

    let activeAfterTrash = try store.loadEntries().map(\.entryID)
    let trashAfterTrash = try store.loadTrashEntries().map(\.entryID).sorted()
    try check(activeAfterTrash == [untouched.entryID], "Batch trash left wrong active entries: \(activeAfterTrash)")
    try check(
        trashAfterTrash == [first.entryID, second.entryID].sorted(),
        "Batch trash did not expose all trashed entries: \(trashAfterTrash)"
    )

    _ = try store.restoreFromTrash(id: first.entryID)
    let activeAfterRestore = Set(try store.loadEntries().map(\.entryID))
    let trashAfterRestore = try store.loadTrashEntries().map(\.entryID)
    try check(
        activeAfterRestore == Set([untouched.entryID, first.entryID]),
        "Restore did not return one entry to active list: \(activeAfterRestore)"
    )
    try check(
        trashAfterRestore == [second.entryID],
        "Restore did not leave the other entry in Trash: \(trashAfterRestore)"
    )

    try store.permanentlyDelete(id: second.entryID)
    try check(
        !store.markdownURL(for: second).path.isEmpty,
        "Permanent delete fixture had an empty markdown path"
    )
    try check(
        !FileManager.default.fileExists(atPath: store.markdownURL(for: second).path),
        "Permanent delete left markdown file on disk"
    )
    try check(
        !FileManager.default.fileExists(atPath: store.sidecarURL(for: second).path),
        "Permanent delete left sidecar file on disk"
    )
    let trashAfterPermanentDelete = try store.loadTrashEntries()
    let activeAfterPermanentDelete = Set(try store.loadEntries().map(\.entryID))
    try check(trashAfterPermanentDelete.isEmpty, "Permanent delete did not remove entry from Trash")
    try check(
        activeAfterPermanentDelete == Set([untouched.entryID, first.entryID]),
        "Permanent delete changed the wrong active entries"
    )
}

#if os(macOS)
func runDraftRecoverySubprocessHelperIfRequested() throws -> Bool {
    let arguments = CommandLine.arguments
    guard arguments.count >= 6,
          arguments[1] == "--draft-recovery-helper" else {
        return false
    }
    let operation = arguments[2]
    let rootID = try JournalRootID(opaqueValue: arguments[3])
    guard let editor = UUID(uuidString: arguments[4]),
          let generation = UInt64(arguments[5]),
          generation > 0 else {
        throw CoreCheckFailure.failed("invalid-draft-recovery-helper-arguments")
    }
    let store = try JournalDraftRecoveryStore(rootID: rootID)

    func record(body: String) -> JournalDraftRecoveryRecord {
        JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: editor,
            generation: generation,
            entryID: nil,
            date: Date(timeIntervalSince1970: 1_750_000_000),
            title: "subprocess-test",
            body: body,
            baseRevision: nil,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_001)
        )
    }

    switch operation {
    case "seed":
        let disposition = try store.save(record(body: "seed"))
        try check(disposition == .saved, "seed-failed")

    case "remove":
        let removed = try store.remove(
            editorInstanceID: editor,
            throughGeneration: generation
        )
        try check(
            removed,
            "remove-failed"
        )

    case "stale-wait":
        guard arguments.count == 8 else {
            throw CoreCheckFailure.failed("invalid-stale-helper-arguments")
        }
        let readyURL = URL(fileURLWithPath: arguments[6])
        let releaseURL = URL(fileURLWithPath: arguments[7])
        try check(
            FileManager.default.createFile(atPath: readyURL.path, contents: Data()),
            "ready-failed"
        )
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: releaseURL.path) {
            guard Date() < deadline else {
                throw CoreCheckFailure.failed("release-timeout")
            }
            usleep(10_000)
        }
        let disposition = try store.save(record(body: "stale"))
        try check(
            disposition == .discarded(latestGeneration: generation),
            "stale-draft-resurrected"
        )

    case "scoped-hold":
        guard arguments.count == 8 else {
            throw CoreCheckFailure.failed("invalid-scoped-holder-arguments")
        }
        let readyURL = URL(fileURLWithPath: arguments[6])
        let releaseURL = URL(fileURLWithPath: arguments[7])
        let seedRecord = record(body: "seed")
        let succeeded: Bool = waitForAsync {
            do {
                let outcome = try await store.withConfirmedJournalMutation(
                    seedRecord,
                    operation: {
                        guard FileManager.default.createFile(
                            atPath: readyURL.path,
                            contents: Data()
                        ) else { return false }
                        let deadline = Date().addingTimeInterval(20)
                        while !FileManager.default.fileExists(
                            atPath: releaseURL.path
                        ) {
                            guard Date() < deadline else { return false }
                            usleep(10_000)
                        }
                        return true
                    }
                )
                guard case .performed(
                    value: let callbackSucceeded,
                    release: .clean
                ) = outcome else { return false }
                return callbackSucceeded
            } catch {
                return false
            }
        }
        try check(succeeded, "scoped-holder-failed")

    case "remove-attempt":
        guard arguments.count == 8 else {
            throw CoreCheckFailure.failed("invalid-remove-attempt-arguments")
        }
        let attemptedURL = URL(fileURLWithPath: arguments[6])
        let completedURL = URL(fileURLWithPath: arguments[7])
        try check(
            FileManager.default.createFile(
                atPath: attemptedURL.path,
                contents: Data()
            ),
            "remove-attempt-marker-failed"
        )
        let removed = try store.remove(
            editorInstanceID: editor,
            throughGeneration: generation
        )
        try check(removed, "remove-attempt-failed")
        try check(
            FileManager.default.createFile(
                atPath: completedURL.path,
                contents: Data()
            ),
            "remove-completed-marker-failed"
        )

    case "save-attempt":
        guard arguments.count == 8 else {
            throw CoreCheckFailure.failed("invalid-save-attempt-arguments")
        }
        let attemptedURL = URL(fileURLWithPath: arguments[6])
        let completedURL = URL(fileURLWithPath: arguments[7])
        try check(
            FileManager.default.createFile(
                atPath: attemptedURL.path,
                contents: Data()
            ),
            "save-attempt-marker-failed"
        )
        let disposition = try store.save(record(body: "next"))
        try check(disposition == .saved, "save-attempt-failed")
        try check(
            FileManager.default.createFile(
                atPath: completedURL.path,
                contents: Data()
            ),
            "save-completed-marker-failed"
        )

    case "verify":
        let recovered = try store.load(editorInstanceID: editor)
        try check(
            recovered == nil,
            "discarded-record-reappeared"
        )
        let nextGeneration = try store.nextGeneration(for: editor)
        try check(
            nextGeneration == generation + 1,
            "durable-floor-was-not-observed"
        )

    case "verify-saved":
        let recovered = try store.load(editorInstanceID: editor)
        try check(
            recovered?.generation == generation,
            "saved-generation-was-not-observed"
        )
        try check(recovered?.body == "next", "saved-body-was-not-observed")

    default:
        throw CoreCheckFailure.failed("unknown-draft-recovery-helper-operation")
    }
    return true
}
#endif

#if os(macOS)
do {
    if try runProductionBranchAuditIfRequested() {
        exit(0)
    }
    if try runDraftRecoverySubprocessHelperIfRequested() {
        exit(0)
    }
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
#endif

let checks: [(String, () throws -> Void)] = [
    ("Non-blocking timeout does not wait for blocked resolver", verifyNonBlockingTimeoutDoesNotWaitForBlockedResolver),
    ("Move Date preserves source media without merging target-day media", verifyMoveDatePreservesSourceMediaWithoutMergingTargetDayMedia),
    ("Same-day entry order stays stable after save", verifySameDayEntryOrderDoesNotChangeAfterSave),
    ("Sidecar uses expected top-level schema", verifySidecarUsesExpectedTopLevelSchema),
    ("iCloud duplicate sidecar filenames are ignored", verifyICloudDuplicateSidecarNamesAreIgnored),
    ("Stale entries-index does not hide synced journal files", verifyStaleEntryIndexDoesNotHideSyncedFiles),
    ("Stale trash index does not hide synced trash files", verifyStaleTrashIndexDoesNotHideSyncedTrashFiles),
    ("iCloud index loads when entries directory cannot be enumerated", verifyICloudIndexLoadsWhenEntriesDirectoryCannotBeEnumerated),
    ("iCloud directory access issue does not clear index", verifyICloudDirectoryAccessIssueDoesNotClearIndex),
    ("Startup loader keeps entries when accessory files fail", verifyStartupLoaderKeepsEntriesWhenAccessoryFilesFail),
    ("Entry collection loader ignores accessory files", verifyEntryCollectionLoaderIgnoresAccessoryFiles),
    ("Batch trash restore and permanent delete lifecycle", verifyBatchTrashRestoreAndPermanentDeleteLifecycle),
]

do {
    for (name, check) in checks {
        try check()
        print("PASS: \(name)")
    }
    print("LocalJournalCoreChecks passed \(checks.count) checks.")
} catch {
    fputs("FAIL: \(error)\n", stderr)
    exit(1)
}
