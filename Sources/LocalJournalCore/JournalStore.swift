import Foundation
import Darwin

public enum JournalStoreError: Error, LocalizedError, Sendable {
    case invalidDateString(String)
    case entryNotFound(String)
    case entryAlreadyExists(String)
    case unstableRead(String)
    case unsafeRollbackItem(path: String, itemType: String)
    case rollbackInspectionFailed(path: String, code: Int32)
    case rollbackFailed(operation: String, original: String, rollback: String)

    public var errorDescription: String? {
        switch self {
        case .invalidDateString(let value):
            return "Invalid journal date string: \(value)"
        case .entryNotFound(let value):
            return "Entry not found: \(value)"
        case .entryAlreadyExists(let value):
            return "Entry already exists for \(value)"
        case .unstableRead(let value):
            return "Journal changed continuously while reading: \(value)"
        case let .unsafeRollbackItem(path, itemType):
            return "Refusing rollback transaction because \(path) is a pre-existing \(itemType), not a regular file"
        case let .rollbackInspectionFailed(path, code):
            return "Could not inspect rollback item at \(path) (POSIX error \(code))"
        case let .rollbackFailed(operation, original, rollback):
            return "\(operation) failed and rollback also failed. Original: \(original). Rollback: \(rollback)"
        }
    }
}

/// Retryable failures of the root documents (journals, templates, places).
public enum JournalRootDocumentError: Error, LocalizedError, Equatable, Sendable {
    /// iCloud lists the file but has not downloaded it yet.
    case notYetDownloaded
    /// iCloud did not hand over the file in time.
    case coordinationTimedOut

    public var errorDescription: String? {
        switch self {
        case .notYetDownloaded:
            return "iCloud is still downloading this journal's settings. Try again in a moment."
        case .coordinationTimedOut:
            return "iCloud is busy with this journal's settings. Try again in a moment."
        }
    }
}

/// Lets the timeout cancel a coordination from another queue.
private final class RootDocumentFileCoordinator: @unchecked Sendable {
    let coordinator = NSFileCoordinator(filePresenter: nil)

    func cancel() {
        coordinator.cancel()
    }
}

private struct JournalEntriesIndex: Codable {
    var dates: [String]
}

private final class JournalStoreRootCoordinator: @unchecked Sendable {
    private let mutationLock = NSRecursiveLock()
    private let stateLock = NSLock()
    private var mutationDepth = 0
    private var generation: UInt64 = 0

    init(name: String) {
        mutationLock.name = "LocalJournal:\(name)"
    }

    func withMutation<T>(_ operation: () throws -> T) rethrows -> T {
        mutationLock.lock()
        let beginsOuterMutation = mutationDepth == 0
        mutationDepth += 1
        if beginsOuterMutation {
            advanceGeneration()
        }
        defer {
            mutationDepth -= 1
            if mutationDepth == 0 {
                advanceGeneration()
            }
            mutationLock.unlock()
        }
        return try operation()
    }

    var generationSnapshot: UInt64 {
        stateLock.withLock { generation }
    }

    private func advanceGeneration() {
        stateLock.withLock {
            generation &+= 1
        }
    }
}

private final class JournalStoreLockRegistry: @unchecked Sendable {
    private let registryLock = NSLock()
    private var coordinatorsByRoot: [String: JournalStoreRootCoordinator] = [:]

    func coordinator(for rootURL: URL, fileManager: FileManager) -> JournalStoreRootCoordinator {
        let key = JournalStore.canonicalRootIdentity(for: rootURL, fileManager: fileManager)
        return registryLock.withLock {
            if let existing = coordinatorsByRoot[key] {
                return existing
            }
            let created = JournalStoreRootCoordinator(name: key)
            coordinatorsByRoot[key] = created
            return created
        }
    }
}

enum JournalStoreFaultPoint: Sendable {
    case beforeRead(URL)
    case beforeAtomicWrite(URL)
    case beforeRemove(URL)
}

typealias JournalStoreFaultInjector = @Sendable (JournalStoreFaultPoint) throws -> Void

public final class JournalStore: @unchecked Sendable {
    private struct CanonicalFileIdentity {
        var url: URL
        var comparisonPath: String
        var volumeSupportsCaseSensitiveNames: Bool?

        func normalized(_ value: String) -> String {
            let normalized = value.precomposedStringWithCanonicalMapping
            guard volumeSupportsCaseSensitiveNames == false else {
                return normalized
            }
            return normalized.lowercased(with: Locale(identifier: "en_US_POSIX"))
        }

        var pathComponents: [String] {
            url.pathComponents.map(normalized)
        }
    }

    public let rootURL: URL
    private let deviceName: String
    private let fileManager: FileManager
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private let rootCoordinator: JournalStoreRootCoordinator
    private let faultInjector: JournalStoreFaultInjector?
    private static let lockRegistry = JournalStoreLockRegistry()

    public convenience init(
        rootURL: URL = JournalStore.defaultRootURL(),
        fileManager: FileManager = .default,
        deviceName: String = DeviceIdentity.currentName
    ) {
        self.init(
            rootURL: rootURL,
            fileManager: fileManager,
            deviceName: deviceName,
            faultInjector: nil
        )
    }

    convenience init(
        testingRootURL rootURL: URL,
        fileManager: FileManager = .default,
        deviceName: String = DeviceIdentity.currentName,
        faultInjector: @escaping JournalStoreFaultInjector
    ) {
        self.init(
            rootURL: rootURL,
            fileManager: fileManager,
            deviceName: deviceName,
            faultInjector: faultInjector
        )
    }

    private init(
        rootURL: URL,
        fileManager: FileManager,
        deviceName: String,
        faultInjector: JournalStoreFaultInjector?
    ) {
        self.rootURL = rootURL
        self.deviceName = deviceName
        self.fileManager = fileManager
        self.faultInjector = faultInjector
        self.rootCoordinator = Self.lockRegistry.coordinator(
            for: rootURL,
            fileManager: fileManager
        )
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        self.encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        self.encoder.dateEncodingStrategy = .iso8601
        self.decoder.dateDecodingStrategy = .iso8601
    }

    public static let iCloudContainerIdentifier = DaypostIdentity.iCloudContainer

    /// Returns the stable, filesystem-aware identity used for root equality and
    /// process-local mutation coordination. Existing symlinks are resolved and
    /// paths on case-insensitive volumes are case-folded.
    public static func canonicalRootIdentity(
        for url: URL,
        fileManager: FileManager = .default
    ) -> String {
        canonicalFileIdentity(for: url, fileManager: fileManager).comparisonPath
    }

    private static func canonicalFileIdentity(
        for url: URL,
        fileManager: FileManager
    ) -> CanonicalFileIdentity {
        let standardized = url.standardizedFileURL
        var existingAncestor = standardized
        var missingComponents: [String] = []

        while !fileManager.fileExists(atPath: existingAncestor.path) {
            let parent = existingAncestor.deletingLastPathComponent()
            guard parent.path != existingAncestor.path else { break }
            missingComponents.append(existingAncestor.lastPathComponent)
            existingAncestor = parent
        }

        let resolvedAncestor: URL
        if fileManager.fileExists(atPath: existingAncestor.path) {
            resolvedAncestor = existingAncestor.resolvingSymlinksInPath().standardizedFileURL
        } else {
            resolvedAncestor = existingAncestor.standardizedFileURL
        }

        let resolved = missingComponents.reversed().reduce(resolvedAncestor) { partial, component in
            partial.appendingPathComponent(component)
        }.standardizedFileURL
        let caseSensitive = try? resolvedAncestor.resourceValues(
            forKeys: [.volumeSupportsCaseSensitiveNamesKey]
        ).volumeSupportsCaseSensitiveNames
        let identity = CanonicalFileIdentity(
            url: resolved,
            comparisonPath: "",
            volumeSupportsCaseSensitiveNames: caseSensitive
        )
        var comparisonPath = identity.normalized(resolved.path)
        while comparisonPath.count > 1 && comparisonPath.hasSuffix("/") {
            comparisonPath.removeLast()
        }
        return CanonicalFileIdentity(
            url: resolved,
            comparisonPath: comparisonPath,
            volumeSupportsCaseSensitiveNames: caseSensitive
        )
    }

    private static func componentsContainSequence(
        _ sequence: [String],
        in components: [String]
    ) -> Bool {
        guard !sequence.isEmpty, components.count >= sequence.count else { return false }
        for start in 0...(components.count - sequence.count) {
            if Array(components[start..<(start + sequence.count)]) == sequence {
                return true
            }
        }
        return false
    }

    public static func defaultRootURL() -> URL {
        let fileManager = FileManager.default
        #if os(iOS)
        // Keep iPhone first paint independent of iCloud container warmup.
        // The app switches to the signed iCloud container during async startup.
        return localDocumentsRootURL(fileManager: fileManager)
        #else
        if let appICloudRoot = appICloudRootURL(fileManager: fileManager) {
            return appICloudRoot
        }

        let fallback = macAppICloudRootFallbackURL(fileManager: fileManager)
        if fileManager.fileExists(atPath: fallback.deletingLastPathComponent().deletingLastPathComponent().path) {
            return fallback
        }
        return legacyVisibleICloudDriveRootURL(fileManager: fileManager)
        #endif
    }

    public static func localDocumentsRootURL(fileManager: FileManager = .default) -> URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documents.appendingPathComponent("LocalJournal", isDirectory: true)
    }

    /// Resolves the Documents namespace owned by an isolated UI-test launch.
    /// macOS runners may supply a token-bound temporary directory so CloudDocs
    /// cannot replace the fixture inode. The override cannot point at an
    /// ordinary journal: its exact directory name must contain the same UUID
    /// that owns the empty-root marker used by the writer gate.
    public static func isolatedUITestDocumentsRootURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaultDocumentsURL: @autoclosure () -> URL? = FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask
        ).first
    ) -> URL? {
        #if UI_TEST_SUPPORT
        guard environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              let rawSuffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
              let rawToken = environment[
                  "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
              ] else { return nil }
        let suffix = rawSuffix.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !suffix.isEmpty,
              suffix.unicodeScalars.allSatisfy({
                  CharacterSet.alphanumerics
                      .union(CharacterSet(charactersIn: "-"))
                      .contains($0)
              }),
              let tokenUUID = UUID(uuidString: token) else { return nil }

        guard let rawOverride = environment[
            "LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT"
        ], !rawOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            // Resolving the real Documents directory can itself enter the
            // macOS protected-folder consent path. Keep it lazy so an exact,
            // token-owned override never asks for unrelated user storage.
            return defaultDocumentsURL()?.standardizedFileURL
        }
        let override = URL(
            fileURLWithPath: rawOverride,
            isDirectory: true
        ).standardizedFileURL
        let dedicatedSharedBase = URL(
            fileURLWithPath: "/private/tmp/LocalJournalMacUITests",
            isDirectory: true
        ).standardizedFileURL
        let expectedName = "LocalJournalMacUITestDocuments-"
            + tokenUUID.uuidString.lowercased()
        guard override.path.hasPrefix("/"),
              override.deletingLastPathComponent() == dedicatedSharedBase,
              let baseValues = try? dedicatedSharedBase.resourceValues(
                  forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
              ),
              baseValues.isDirectory == true,
              baseValues.isSymbolicLink != true,
              override.lastPathComponent == expectedName,
              let values = try? override.resourceValues(
                  forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
              ),
              values.isDirectory == true,
              values.isSymbolicLink != true else { return nil }
        return override
        #else
        _ = environment
        _ = defaultDocumentsURL
        return nil
        #endif
    }

    public static func localDevelopmentRootURL(fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? fileManager.temporaryDirectory
        return applicationSupport.appendingPathComponent("LocalJournalLocal", isDirectory: true)
    }

    public static func appICloudRootURL(fileManager: FileManager = .default) -> URL? {
        iCloudRootURL(for: iCloudContainerIdentifier, fileManager: fileManager)
    }

    private static func iCloudRootURL(for identifier: String, fileManager: FileManager = .default) -> URL? {
        fileManager.url(forUbiquityContainerIdentifier: identifier)?
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LocalJournal", isDirectory: true)
    }

    public static func isAppICloudContainerRoot(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let identity = canonicalFileIdentity(for: url, fileManager: fileManager)
        let expected = identity.normalized(
            iCloudMobileDocumentsDirectoryName(for: iCloudContainerIdentifier)
        )
        return identity.pathComponents.contains(expected)
    }

    public static func isAppOwnedICloudContainerLikeRoot(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let identity = canonicalFileIdentity(for: url, fileManager: fileManager)
        let components = identity.pathComponents
        let library = identity.normalized("Library")
        let mobileDocuments = identity.normalized("Mobile Documents")
        let iCloudPrefix = identity.normalized("iCloud~")
        let documents = identity.normalized("Documents")
        let localJournal = identity.normalized("LocalJournal")

        guard components.count >= 5 else { return false }
        for index in 0...(components.count - 3) {
            guard components[index] == library,
                  components[index + 1] == mobileDocuments,
                  components[index + 2].hasPrefix(iCloudPrefix)
            else {
                continue
            }
            let remaining = Array(components[(index + 3)...])
            if componentsContainSequence([documents, localJournal], in: remaining) {
                return true
            }
        }
        return false
    }

    public static func isStaleAppICloudContainerRoot(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        isAppOwnedICloudContainerLikeRoot(url, fileManager: fileManager)
            && !isAppICloudContainerRoot(url, fileManager: fileManager)
    }

    public static func iCloudMobileDocumentsDirectoryName(for identifier: String) -> String {
        identifier.replacingOccurrences(of: ".", with: "~")
    }

    public static func isLocalDocumentsRoot(_ url: URL, fileManager: FileManager = .default) -> Bool {
        canonicalRootIdentity(for: url, fileManager: fileManager)
            == canonicalRootIdentity(
                for: localDocumentsRootURL(fileManager: fileManager),
                fileManager: fileManager
            )
    }

    #if os(macOS)
    public static func macAppICloudRootFallbackURL(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Mobile Documents/\(iCloudMobileDocumentsDirectoryName(for: iCloudContainerIdentifier))",
                isDirectory: true
            )
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("LocalJournal", isDirectory: true)
    }

    public static func legacyVisibleICloudDriveRootURL(fileManager: FileManager = .default) -> URL {
        fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
            .appendingPathComponent("LocalJournal", isDirectory: true)
    }

    public static func isLegacyVisibleICloudDriveRoot(
        _ url: URL,
        fileManager: FileManager = .default
    ) -> Bool {
        let identity = canonicalFileIdentity(for: url, fileManager: fileManager)
        let expected = [
            identity.normalized("Library"),
            identity.normalized("Mobile Documents"),
            identity.normalized("com~apple~CloudDocs"),
            identity.normalized("LocalJournal"),
        ]
        return componentsContainSequence(expected, in: identity.pathComponents)
    }
    #endif

    public func entriesRootURL() -> URL {
        rootURL.appendingPathComponent("entries", isDirectory: true)
    }

    public func templatesURL() -> URL {
        rootURL.appendingPathComponent("templates.json")
    }

    /// Journals and entry membership (issue #8). Older builds ignore this
    /// root-level file and simply show every entry together.
    public func journalLibraryURL() -> URL {
        rootURL.appendingPathComponent("journals.json")
    }

    public func locationNamesURL() -> URL {
        rootURL.appendingPathComponent("location-names.json")
    }

    public func entriesIndexURL() -> URL {
        rootURL.appendingPathComponent("entries-index.json")
    }

    public func trashedEntriesIndexURL() -> URL {
        rootURL.appendingPathComponent("trashed-entries-index.json")
    }

    /// Reads only the small legacy-compatible active-entry inventory. This is
    /// intentionally separate from `loadEntries()` so a fresh iCloud device
    /// can discover exact entry paths without enumerating or materializing the
    /// complete journal tree first.
    public func loadActiveEntryIndexStorageIDs() throws -> [String]? {
        try loadIndexedEntryDates().map(cleanedIndexEntryIDs)
    }

    /// Reads only the small legacy-compatible trash inventory. Callers may
    /// load this independently from the active index because File Provider can
    /// materialize the two files at different times.
    public func loadTrashedEntryIndexStorageIDs() throws -> [String]? {
        try loadIndexedTrashDates().map(cleanedIndexEntryIDs)
    }

    /// Requests only the small files required to discover the journal
    /// inventory. Entry pairs are deliberately excluded: the iOS hydration
    /// coordinator admits those by viewport priority so a fresh install never
    /// turns one metadata refresh into a whole-library download.
    public func requestUbiquitousJournalMetadataDownload() {
        guard Self.isAppICloudContainerRoot(rootURL) else { return }

        func requestDownload(_ url: URL) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }

        requestDownload(rootURL)
        requestDownload(entriesRootURL())
        requestDownload(entriesIndexURL())
        requestDownload(trashedEntriesIndexURL())
        requestDownload(templatesURL())
        requestDownload(journalLibraryURL())
        requestDownload(locationNamesURL())
    }

    /// A recovery backup copies every file in the journal root and refuses a
    /// placeholder, but nothing else downloads the folders this device never
    /// reads (conflict and diagnostic archives), so setup retried forever.
    /// The root holds only text and archive files (media stay in Photos), so
    /// a backup that found a placeholder asks for every non-current file.
    public func requestUbiquitousBackupSourceDownload(limit: Int = 4_096) {
        guard Self.isAppICloudContainerRoot(rootURL) else { return }
        try? fileManager.startDownloadingUbiquitousItem(at: rootURL)
        guard let enumerator = fileManager.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [
                .isRegularFileKey,
                .ubiquitousItemDownloadingStatusKey,
            ],
            options: []
        ) else { return }
        var requested = 0
        for case let url as URL in enumerator {
            guard requested < limit else { break }
            let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .ubiquitousItemDownloadingStatusKey]
            )
            guard values?.isRegularFile == true,
                  values?.ubiquitousItemDownloadingStatus != .current
            else { continue }
            try? fileManager.startDownloadingUbiquitousItem(at: url)
            requested += 1
        }
    }

    /// Materializes only LocalJournal's hidden writer/control-plane records.
    /// This work may be necessary before production writing can be enabled,
    /// but it must never enqueue visible entry pairs or media. Already-current
    /// files do not consume the bounded request budget, allowing later retries
    /// to advance through a large control plane instead of replaying its head.
    public func requestUbiquitousProductionControlPlaneDownload(
        limit: Int = 256
    ) {
        guard Self.isAppICloudContainerRoot(rootURL) else { return }

        func requestDownload(_ url: URL) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }

        var requested = 0
        func requestControlPlaneFile(_ url: URL) {
            guard requested < limit else { return }
            requestDownload(url)
            requested += 1
        }

        // Writer authorization and authoritative revision history live below
        // the hidden `.localjournal` namespace. File Provider may materialize
        // the visible entry pairs while leaving these control-plane files as
        // placeholders. Prioritise them before the visible journal inventory;
        // otherwise a second device can read every entry yet remain unable to
        // register itself for safe writing.
        let controlPlaneRoot = rootURL.appendingPathComponent(
            ".localjournal",
            isDirectory: true
        )
        requestDownload(rootURL)
        requestDownload(controlPlaneRoot)
        let keys: [URLResourceKey] = [
            .isRegularFileKey,
            .isDirectoryKey,
            .isUbiquitousItemKey,
            .ubiquitousItemDownloadingStatusKey
        ]
        if let controlPlaneEnumerator = fileManager.enumerator(
            at: controlPlaneRoot,
            includingPropertiesForKeys: keys,
            options: []
        ) {
            for case let url as URL in controlPlaneEnumerator {
                if requested >= limit { break }
                let values = try? url.resourceValues(
                    forKeys: [
                        .isDirectoryKey,
                        .isRegularFileKey,
                        .ubiquitousItemDownloadingStatusKey,
                    ]
                )
                // Being able to enumerate a directory proves its metadata is
                // already available. Spend the budget on unread file payloads.
                if values?.isDirectory == true { continue }
                guard values?.isRegularFile != false else { continue }
                if values?.ubiquitousItemDownloadingStatus == .current {
                    continue
                }
                requestControlPlaneFile(url)
            }
        }
    }

    public func markdownURL(for date: Date) -> URL {
        markdownURL(for: DateFormatting.dayString(from: date))
    }

    public func markdownURL(for entry: JournalEntry) -> URL {
        markdownURL(for: entry.entryID)
    }

    public func markdownURL(forEntryID entryID: String) -> URL {
        markdownURL(for: entryID)
    }

    public func sidecarURL(for date: Date) -> URL {
        sidecarURL(for: DateFormatting.dayString(from: date))
    }

    public func sidecarURL(for entry: JournalEntry) -> URL {
        sidecarURL(for: entry.entryID)
    }

    public func sidecarURL(forEntryID entryID: String) -> URL {
        sidecarURL(for: entryID)
    }

    public func fileSnapshot(for date: Date) -> JournalEntryFileSnapshot {
        let day = DateFormatting.dayString(from: date)
        return fileSnapshotUnlocked(forEntryID: day)
    }

    public func fileSnapshot(forEntryID entryID: String) -> JournalEntryFileSnapshot {
        fileSnapshotUnlocked(forEntryID: entryID)
    }

    private func fileSnapshotUnlocked(forEntryID entryID: String) -> JournalEntryFileSnapshot {
        let fileID = normalizedEntryID(entryID)
        let markdown = fileState(for: markdownURL(for: fileID))
        let sidecar = fileState(for: sidecarURL(for: fileID))
        return JournalEntryFileSnapshot(
            markdownModificationDate: markdown.modificationDate,
            markdownFileSize: markdown.size,
            markdownContentDigest: contentDigest(for: markdownURL(for: fileID)),
            sidecarModificationDate: sidecar.modificationDate,
            sidecarFileSize: sidecar.size
        )
    }

    public func loadEntries() throws -> [JournalEntry] {
        try withConsistentRead {
            try loadEntries(includeTrashed: false)
        }
    }

    public func loadTrashEntries() throws -> [JournalEntry] {
        try withConsistentRead {
            try loadTrashEntriesUnlocked()
        }
    }

    private func loadTrashEntriesUnlocked() throws -> [JournalEntry] {
        var merged: [String: JournalEntry] = [:]
        let indexedDates = try loadIndexedTrashDates() ?? []
        if !indexedDates.isEmpty {
            for entry in try loadEntries(for: indexedDates, includeTrashed: true) {
                merged[entry.entryID] = entry
            }
        }
        if !shouldDeferEntriesDirectoryScan() {
            do {
                for entry in try scanEntries(includeTrashed: true) {
                    merged[entry.entryID] = entry
                }
            } catch {
                guard shouldIgnoreICloudEnumerationError(error) else { throw error }
            }
        }
        return merged.values
            .filter(\.sidecar.isTrashed)
            .sorted(by: Self.sortEntries)
    }

    private func loadEntries(includeTrashed: Bool) throws -> [JournalEntry] {
        var merged: [String: JournalEntry] = [:]
        if let indexedDates = try loadIndexedEntryDates(), !indexedDates.isEmpty {
            for entry in try loadEntries(for: indexedDates, includeTrashed: includeTrashed) {
                merged[entry.entryID] = entry
            }
        }

        if !shouldDeferEntriesDirectoryScan() {
            do {
                for entry in try scanEntries(includeTrashed: includeTrashed) {
                    merged[entry.entryID] = entry
                }
            } catch {
                guard shouldIgnoreICloudEnumerationError(error) else { throw error }
            }
        }
        return merged.values.sorted(by: Self.sortEntries)
    }

    private func scanEntries(includeTrashed: Bool) throws -> [JournalEntry] {
        let root = entriesRootURL()
        guard directoryExists(at: root) else { return [] }

        var entries: [JournalEntry] = []
        let years = try fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for year in years where year.lastPathComponent.allSatisfy(\.isNumber) && directoryExists(at: year) {
            let months = try fileManager.contentsOfDirectory(
                at: year,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
            for month in months where month.lastPathComponent.allSatisfy(\.isNumber) && directoryExists(at: month) {
                let files = try fileManager.contentsOfDirectory(
                    at: month,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
                let entryIDs = Set(files.compactMap { url -> String? in
                    guard (url.pathExtension == "md" || url.pathExtension == "json") && regularFileExists(at: url) else {
                        return nil
                    }
                    let entryID = url.deletingPathExtension().lastPathComponent
                    guard Self.isEntryFileID(entryID),
                          let day = Self.dayString(fromEntryID: entryID),
                          DateFormatting.day(from: day) != nil
                    else {
                        return nil
                    }
                    return entryID
                })

                for entryID in entryIDs {
                    let entry = try loadEntryUnlocked(id: entryID)
                    if entry.hasUserVisibleContent && entry.sidecar.isTrashed == includeTrashed {
                        entries.append(entry)
                    }
                }
            }
        }
        return entries.sorted(by: Self.sortEntries)
    }

    private func loadEntries(for entryIDs: [String], includeTrashed: Bool) throws -> [JournalEntry] {
        var entries: [JournalEntry] = []
        for entryID in Set(entryIDs) where Self.isEntryFileID(entryID) {
            requestUbiquitousEntryFilesIfNeeded(for: entryID)
            let entry: JournalEntry
            do {
                entry = try loadEntryUnlocked(id: entryID)
            } catch {
                guard shouldIgnoreICloudEnumerationError(error) else { throw error }
                continue
            }
            if entry.hasUserVisibleContent && entry.sidecar.isTrashed == includeTrashed {
                entries.append(entry)
            }
        }
        return entries.sorted(by: Self.sortEntries)
    }

    public func loadEntry(for date: Date) throws -> JournalEntry {
        let day = DateFormatting.dayString(from: date)
        return try loadEntry(id: day)
    }

    public func loadEntry(id entryID: String) throws -> JournalEntry {
        try withConsistentRead {
            try loadEntryUnlocked(id: entryID)
        }
    }

    private func loadEntryUnlocked(id entryID: String) throws -> JournalEntry {
        let fileID = normalizedEntryID(entryID)
        guard let day = Self.dayString(fromEntryID: fileID),
              let parsedDate = DateFormatting.day(from: day)
        else {
            throw JournalStoreError.invalidDateString(entryID)
        }
        let markdownURL = markdownURL(for: fileID)
        let sidecarURL = sidecarURL(for: fileID)
        let markdownState = fileState(for: markdownURL)
        let body: String
        if regularFileExists(at: markdownURL), (markdownState.size ?? 0) > 0 {
            try faultInjector?(.beforeRead(markdownURL))
            body = try String(contentsOf: markdownURL, encoding: .utf8)
        } else {
            body = ""
        }
        var sidecar: JournalSidecar
        if regularFileExists(at: sidecarURL) {
            try faultInjector?(.beforeRead(sidecarURL))
            sidecar = try decoder.decode(JournalSidecar.self, from: Data(contentsOf: sidecarURL))
        } else {
            sidecar = JournalSidecar(entryID: fileID, date: day)
        }
        sidecar.entryID = sidecar.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fileID : sidecar.entryID
        sidecar.date = day
        return JournalEntry(date: parsedDate, body: body, sidecar: sidecar, entryID: fileID)
    }

    public func createEntry(on date: Date, title: String = "", body: String = "", mediaRefs: [MediaRef] = []) throws -> JournalEntry {
        try withIOLock {
            let day = DateFormatting.dayString(from: date)
            guard let parsedDate = DateFormatting.day(from: day) else {
                throw JournalStoreError.invalidDateString(day)
            }
            let entryID = availableEntryID(for: day)
            let now = Date()
            var sidecar = JournalSidecar(
                entryID: entryID,
                date: day,
                createdAt: now,
                updatedAt: now
            )
            sidecar.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            sidecar.mediaRefs = Self.merge(existing: [], incoming: mediaRefs)
            sidecar.pinnedMedia = sidecar.mediaRefs
            let entry = JournalEntry(date: parsedDate, body: body, sidecar: sidecar, entryID: entryID)
            try saveUnlocked(entry)
            return try loadEntryUnlocked(id: entryID)
        }
    }

    public func loadTemplates() throws -> [JournalTemplate] {
        let templates = try readRootDocument(
            at: templatesURL(),
            decode: decodeTemplates,
            merge: Self.mergedTemplates
        ).value ?? []
        return templates
            .filter(\.isUsable)
            .sorted { lhs, rhs in
                lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
    }

    public func saveTemplates(_ templates: [JournalTemplate]) throws {
        let url = templatesURL()
        try coordinateRootDocumentWrite(at: url) { url in
            try atomicWrite(encoder.encode(Self.cleanedTemplates(templates)), to: url)
        }
    }

    @discardableResult
    public func upsertTemplate(_ template: JournalTemplate) throws -> [JournalTemplate] {
        let cleaned = JournalTemplate(
            id: template.id,
            title: template.title,
            body: template.body,
            updatedAt: Date()
        )
        try updateTemplates { templates in
            if let index = templates.firstIndex(where: { $0.id == template.id }) {
                if cleaned.isUsable {
                    templates[index] = cleaned
                } else {
                    templates.remove(at: index)
                }
            } else if cleaned.isUsable {
                templates.append(cleaned)
            }
        }
        return try loadTemplates()
    }

    @discardableResult
    public func deleteTemplate(id: JournalTemplate.ID) throws -> [JournalTemplate] {
        try updateTemplates { templates in
            templates.removeAll { $0.id == id }
        }
        return try loadTemplates()
    }

    public func loadJournalLibrary() throws -> JournalLibrary {
        try readRootDocument(
            at: journalLibraryURL(),
            decode: decodeJournalLibrary,
            merge: { $0.merged(with: $1) }
        ).value ?? .empty
    }

    /// Applies `change` to the newest copy on disk merged with `known`, so an
    /// edit never discards journals another device wrote in the meantime.
    @discardableResult
    public func updateJournalLibrary(
        merging known: JournalLibrary,
        _ change: (inout JournalLibrary) throws -> Void
    ) throws -> JournalLibrary {
        // A file this build cannot read is left untouched rather than replaced.
        try updateRootDocument(
            at: journalLibraryURL(),
            decode: decodeJournalLibrary,
            merge: { $0.merged(with: $1) },
            encode: { try encoder.encode($0) }
        ) { current in
            var library = (current ?? .empty).merged(with: known)
            try change(&library)
            library.schemaVersion = JournalLibrary.currentSchemaVersion
            return library
        }
    }

    public func loadLocationNames() throws -> [JournalLocationName] {
        let names = try readRootDocument(
            at: locationNamesURL(),
            decode: decodeLocationNames,
            merge: Self.mergedLocationNames
        ).value ?? []
        return names
            .filter(\.isUsable)
            .sorted(by: Self.sortLocationNames)
    }

    public func saveLocationNames(_ names: [JournalLocationName]) throws {
        let url = locationNamesURL()
        try coordinateRootDocumentWrite(at: url) { url in
            try atomicWrite(encoder.encode(Self.cleanedLocationNames(names)), to: url)
        }
    }

    @discardableResult
    public func upsertLocationName(_ locationName: JournalLocationName) throws -> [JournalLocationName] {
        let cleaned = JournalLocationName(
            clusterKey: locationName.clusterKey,
            name: locationName.name,
            updatedAt: Date()
        )
        guard !cleaned.clusterKey.isEmpty else {
            return try loadLocationNames()
        }
        try updateLocationNames { names in
            names.removeAll { $0.clusterKey == cleaned.clusterKey }
            if cleaned.isUsable {
                names.append(cleaned)
            }
        }
        return try loadLocationNames()
    }

    @discardableResult
    public func deleteLocationName(clusterKey: String) throws -> [JournalLocationName] {
        let normalizedKey = clusterKey.trimmingCharacters(in: .whitespacesAndNewlines)
        try updateLocationNames { names in
            names.removeAll { $0.clusterKey == normalizedKey }
        }
        return try loadLocationNames()
    }

    // MARK: Root documents

    /// templates.json, journals.json and location-names.json are small
    /// whole-file documents every device rewrites. When two devices edit one
    /// while either is offline, iCloud keeps one copy and parks the other as
    /// an unresolved conflict version that nothing else reads. Every read
    /// therefore folds those versions in, and every write runs under file
    /// coordination (so iCloud hands over its newest copy first), writes the
    /// merged result and resolves them. A deletion with no tombstone (a
    /// template or place name) can come back from a conflict version; that
    /// is the safe direction, since nothing typed is ever dropped.
    private func updateTemplates(
        _ change: (inout [JournalTemplate]) throws -> Void
    ) throws {
        try updateRootDocument(
            at: templatesURL(),
            decode: decodeTemplates,
            merge: Self.mergedTemplates,
            encode: { try encoder.encode($0) }
        ) { current in
            var templates = current ?? []
            try change(&templates)
            return Self.cleanedTemplates(templates)
        }
    }

    private func updateLocationNames(
        _ change: (inout [JournalLocationName]) throws -> Void
    ) throws {
        try updateRootDocument(
            at: locationNamesURL(),
            decode: decodeLocationNames,
            merge: Self.mergedLocationNames,
            encode: { try encoder.encode($0) }
        ) { current in
            var names = current ?? []
            try change(&names)
            return Self.cleanedLocationNames(names)
        }
    }

    private func decodeTemplates(_ data: Data) throws -> [JournalTemplate] {
        try decoder.decode([JournalTemplate].self, from: data)
    }

    private func decodeLocationNames(_ data: Data) throws -> [JournalLocationName] {
        try decoder.decode([JournalLocationName].self, from: data)
    }

    private func decodeJournalLibrary(_ data: Data) throws -> JournalLibrary {
        let library = try decoder.decode(JournalLibrary.self, from: data)
        guard library.schemaVersion <= JournalLibrary.currentSchemaVersion else {
            throw JournalLibraryError.unsupportedSchema(library.schemaVersion)
        }
        return library.normalizingLegacyMembershipKeys()
    }

    /// Each template keeps its most recently updated copy.
    static func mergedTemplates(
        _ current: [JournalTemplate],
        _ other: [JournalTemplate]
    ) -> [JournalTemplate] {
        var byID: [UUID: JournalTemplate] = [:]
        for template in current + other {
            if let existing = byID[template.id], existing.updatedAt >= template.updatedAt {
                continue
            }
            byID[template.id] = template
        }
        return byID.values.sorted { $0.id.uuidString < $1.id.uuidString }
    }

    /// Each place keeps its most recently updated name.
    static func mergedLocationNames(
        _ current: [JournalLocationName],
        _ other: [JournalLocationName]
    ) -> [JournalLocationName] {
        var byCluster: [String: JournalLocationName] = [:]
        for name in current + other {
            if let existing = byCluster[name.clusterKey], existing.updatedAt >= name.updatedAt {
                continue
            }
            byCluster[name.clusterKey] = name
        }
        return byCluster.values.sorted(by: sortLocationNames)
    }

    private static func cleanedTemplates(_ templates: [JournalTemplate]) -> [JournalTemplate] {
        let now = Date()
        return templates
            .map {
                JournalTemplate(
                    id: $0.id,
                    title: $0.title,
                    body: $0.body,
                    updatedAt: $0.updatedAt
                )
            }
            .filter(\.isUsable)
            .sorted { lhs, rhs in
                lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
            .map {
                JournalTemplate(
                    id: $0.id,
                    title: $0.title,
                    body: $0.body,
                    updatedAt: $0.updatedAt > .distantPast ? $0.updatedAt : now
                )
            }
    }

    private static func cleanedLocationNames(
        _ names: [JournalLocationName]
    ) -> [JournalLocationName] {
        let now = Date()
        var byCluster: [String: JournalLocationName] = [:]
        for name in names {
            let cleaned = JournalLocationName(
                clusterKey: name.clusterKey,
                name: name.name,
                updatedAt: name.updatedAt > .distantPast ? name.updatedAt : now
            )
            guard cleaned.isUsable else { continue }
            byCluster[cleaned.clusterKey] = cleaned
        }
        return byCluster.values.sorted(by: sortLocationNames)
    }

    /// Reads a root document plus every unresolved iCloud conflict version
    /// of it. A file iCloud lists but has not downloaded (its `.name.icloud`
    /// placeholder is present) is not "empty": treating it so would let the
    /// next write replace a copy this device never read.
    private func readRootDocument<Value>(
        at url: URL,
        decode: (Data) throws -> Value,
        merge: (Value, Value) -> Value
    ) throws -> (value: Value?, mergedConflicts: [NSFileVersion]) {
        var value: Value?
        if regularFileExists(at: url) {
            value = try decode(Data(contentsOf: url))
        } else if regularFileExists(at: Self.iCloudPlaceholderURL(for: url)) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
            throw JournalRootDocumentError.notYetDownloaded
        }
        var mergedConflicts: [NSFileVersion] = []
        for version in NSFileVersion.unresolvedConflictVersionsOfItem(at: url) ?? [] {
            // A version this build cannot read stays unresolved for a build
            // that can, rather than being marked handled.
            guard let data = try? Data(contentsOf: version.url),
                  let other = try? decode(data) else { continue }
            value = value.map { merge($0, other) } ?? other
            mergedConflicts.append(version)
        }
        return (value, mergedConflicts)
    }

    @discardableResult
    private func updateRootDocument<Value>(
        at url: URL,
        decode: (Data) throws -> Value,
        merge: (Value, Value) -> Value,
        encode: (Value) throws -> Data,
        change: (Value?) throws -> Value
    ) throws -> Value {
        try coordinateRootDocumentWrite(at: url) { url in
            let read = try readRootDocument(at: url, decode: decode, merge: merge)
            let updated = try change(read.value)
            try atomicWrite(encode(updated), to: url)
            // Only after the merged copy is durable may the parked versions go.
            for version in read.mergedConflicts {
                version.isResolved = true
                try? version.remove()
            }
            return updated
        }
    }

    /// Reads and writes `url` under one NSFileCoordinator merge, so iCloud
    /// delivers its newest copy before the read and does not swap the file
    /// mid-update. Coordination waits on the iCloud daemon (for example to
    /// download), so it is bounded: a timeout fails the write retryably
    /// instead of holding the journal mutation lane indefinitely.
    private func coordinateRootDocumentWrite<T>(
        at url: URL,
        timeout: TimeInterval = 15,
        _ body: (URL) throws -> T
    ) throws -> T {
        let coordinator = RootDocumentFileCoordinator()
        let deadline = DispatchWorkItem { [coordinator] in
            coordinator.cancel()
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeout,
            execute: deadline
        )
        defer { deadline.cancel() }
        var coordinationError: NSError?
        var result: Result<T, Error>?
        coordinator.coordinator.coordinate(
            readingItemAt: url,
            options: [],
            writingItemAt: url,
            options: .forMerging,
            error: &coordinationError
        ) { _, writingURL in
            result = Result { try body(writingURL) }
        }
        if let result {
            return try result.get()
        }
        if let coordinationError,
           !(coordinationError.domain == NSCocoaErrorDomain
               && coordinationError.code == NSUserCancelledError) {
            throw coordinationError
        }
        throw JournalRootDocumentError.coordinationTimedOut
    }

    static func iCloudPlaceholderURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    private func withIOLock<T>(_ operation: () throws -> T) rethrows -> T {
        try rootCoordinator.withMutation(operation)
    }

    private func withConsistentRead<T>(_ operation: () throws -> T) throws -> T {
        let retryLimit = 250
        for _ in 0..<retryLimit {
            let before = rootCoordinator.generationSnapshot
            guard before.isMultiple(of: 2) else {
                Thread.sleep(forTimeInterval: 0.002)
                continue
            }

            let result = Result { try operation() }
            let after = rootCoordinator.generationSnapshot
            if before == after, after.isMultiple(of: 2) {
                return try result.get()
            }
        }
        throw JournalStoreError.unstableRead(rootURL.path)
    }

    private enum FileRollbackItemKind {
        case absent
        case regular
        case nonRegular(String)
    }

    private enum FileRollbackOriginalState {
        case absent
        case regular(Data)
    }

    private struct FileRollbackSnapshot {
        let url: URL
        let originalState: FileRollbackOriginalState
    }

    private func withFileRollback<T>(
        operationName: String,
        urls: [URL],
        operation: () throws -> T
    ) throws -> T {
        var seenPaths: Set<String> = []
        let snapshots = try urls.compactMap { url -> FileRollbackSnapshot? in
            guard seenPaths.insert(url.standardizedFileURL.path).inserted else {
                return nil
            }
            switch try rollbackItemKind(at: url) {
            case .absent:
                return FileRollbackSnapshot(url: url, originalState: .absent)
            case .regular:
                return FileRollbackSnapshot(
                    url: url,
                    originalState: .regular(try Data(contentsOf: url))
                )
            case .nonRegular(let itemType):
                throw JournalStoreError.unsafeRollbackItem(
                    path: url.path,
                    itemType: itemType
                )
            }
        }

        do {
            return try operation()
        } catch {
            do {
                for snapshot in snapshots.reversed() {
                    let currentKind = try rollbackItemKind(at: snapshot.url)
                    switch (snapshot.originalState, currentKind) {
                    case let (.regular(data), .absent),
                         let (.regular(data), .regular):
                        try atomicWrite(data, to: snapshot.url, invokeFaultInjector: false)
                    case (.absent, .regular):
                        // The path was absent at transaction start, and all JournalStore
                        // mutation is serialized by the root coordinator. Only a regular
                        // file created by this transaction is eligible for rollback removal.
                        try fileManager.removeItem(at: snapshot.url)
                    case (.absent, .absent):
                        break
                    case let (_, .nonRegular(itemType)):
                        throw JournalStoreError.unsafeRollbackItem(
                            path: snapshot.url.path,
                            itemType: itemType
                        )
                    }
                }
            } catch let rollbackError {
                throw JournalStoreError.rollbackFailed(
                    operation: operationName,
                    original: String(describing: error),
                    rollback: String(describing: rollbackError)
                )
            }
            throw error
        }
    }

    private func rollbackItemKind(at url: URL) throws -> FileRollbackItemKind {
        var info = stat()
        var inspectionError: Int32?
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else {
                inspectionError = EINVAL
                return -1
            }
            let status = lstat(path, &info)
            if status != 0 {
                inspectionError = errno
            }
            return status
        }

        if result != 0 {
            let code = inspectionError ?? EIO
            if code == ENOENT {
                return .absent
            }
            throw JournalStoreError.rollbackInspectionFailed(path: url.path, code: code)
        }

        switch info.st_mode & S_IFMT {
        case S_IFREG:
            return .regular
        case S_IFDIR:
            return .nonRegular("directory")
        case S_IFLNK:
            return .nonRegular("symbolic link")
        case S_IFIFO:
            return .nonRegular("FIFO")
        case S_IFSOCK:
            return .nonRegular("socket")
        case S_IFCHR:
            return .nonRegular("character device")
        case S_IFBLK:
            return .nonRegular("block device")
        default:
            return .nonRegular("special filesystem item")
        }
    }

    public func save(_ entry: JournalEntry) throws {
        try withIOLock {
            try saveUnlocked(entry)
        }
    }

    @discardableResult
    public func saveText(entryID: String, title: String, body: String) throws -> JournalEntry {
        try withIOLock {
            var current = try loadEntryUnlocked(id: entryID)
            current.body = body
            current.sidecar.title = title
            try saveUnlocked(current)
            return try loadEntryUnlocked(id: current.id)
        }
    }

    private func saveUnlocked(_ entry: JournalEntry) throws {
        try fileManager.createDirectory(at: dayDirectory(for: entry.dateString), withIntermediateDirectories: true)
        let entryID = normalizedEntryID(entry.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? entry.dateString : entry.entryID)
        var sidecar = entry.sidecar
        sidecar.entryID = entryID
        sidecar.date = entry.dateString
        sidecar.title = entry.sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        sidecar.updatedAt = Date()
        sidecar.lastEditedDevice = deviceName

        let markdown = markdownURL(for: entryID)
        let sidecarFile = sidecarURL(for: entryID)
        try withFileRollback(
            operationName: "Save entry \(entryID)",
            urls: [markdown, sidecarFile, entriesIndexURL(), trashedEntriesIndexURL()]
        ) {
            try atomicWrite(Data(entry.body.utf8), to: markdown)
            try atomicWrite(encoder.encode(sidecar), to: sidecarFile)
            try updateEntriesIndex(adding: entryID)
            if sidecar.isTrashed {
                try updateTrashIndex(adding: entryID)
            } else {
                try updateTrashIndex(removing: entryID)
            }
        }
    }

    @discardableResult
    private func updateSidecar(
        forEntryID entryID: String,
        _ mutation: (inout JournalSidecar) throws -> Void,
        validate: ((JournalEntry) throws -> Void)? = nil
    ) throws -> JournalEntry {
        try withIOLock {
            var entry = try loadEntryUnlocked(id: entryID)
            try validate?(entry)
            try mutation(&entry.sidecar)
            try saveSidecarUnlocked(entry.sidecar, for: entry)
            return try loadEntryUnlocked(id: entry.id)
        }
    }

    private func saveSidecarUnlocked(_ sidecarToSave: JournalSidecar, for entry: JournalEntry) throws {
        try fileManager.createDirectory(at: dayDirectory(for: entry.dateString), withIntermediateDirectories: true)
        let entryID = normalizedEntryID(
            entry.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? entry.dateString
                : entry.entryID
        )
        var sidecar = sidecarToSave
        sidecar.entryID = entryID
        sidecar.date = entry.dateString
        sidecar.title = sidecar.title.trimmingCharacters(in: .whitespacesAndNewlines)
        sidecar.updatedAt = Date()
        sidecar.lastEditedDevice = deviceName

        let sidecarFile = sidecarURL(for: entryID)
        try withFileRollback(
            operationName: "Update sidecar \(entryID)",
            urls: [sidecarFile, entriesIndexURL(), trashedEntriesIndexURL()]
        ) {
            try atomicWrite(encoder.encode(sidecar), to: sidecarFile)
            try updateEntriesIndex(adding: entryID)
            if sidecar.isTrashed {
                try updateTrashIndex(adding: entryID)
            } else {
                try updateTrashIndex(removing: entryID)
            }
        }
    }

    public func saveConflictCopy(_ entry: JournalEntry, replacing existingURL: URL? = nil) throws -> URL {
        try withIOLock {
            try fileManager.createDirectory(at: dayDirectory(for: entry.dateString), withIntermediateDirectories: true)
            let entryID = normalizedEntryID(
                entry.entryID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? entry.dateString
                    : entry.entryID
            )
            let url: URL
            if let existingURL {
                url = existingURL
            } else {
                let suffix = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
                url = dayDirectory(for: entry.dateString)
                    .appendingPathComponent("\(entryID)-conflict-\(suffix).md")
            }
            try atomicWrite(Data(entry.exportMarkdown.utf8), to: url)
            return url
        }
    }

    public func upsertMediaRefs(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try upsertMediaRefs(refs, forEntryID: entry.entryID)
    }

    public func upsertMediaRefs(_ refs: [MediaRef], forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.mediaRefs = Self.merge(existing: sidecar.mediaRefs, incoming: refs)
            sidecar.pinnedMedia = Self.refreshOrganizedRefs(sidecar.pinnedMedia, from: sidecar.mediaRefs)
            sidecar.hiddenMedia = Self.refreshOrganizedRefs(sidecar.hiddenMedia, from: sidecar.mediaRefs)
        }
    }

    public func updateMediaAvailability(
        _ ref: MediaRef,
        result: MediaAvailabilityResult,
        for date: Date
    ) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try updateMediaAvailability(ref, result: result, forEntryID: entry.entryID)
    }

    public func updateMediaAvailability(
        _ ref: MediaRef,
        result: MediaAvailabilityResult,
        forEntryID entryID: String
    ) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.mediaRefs = Self.updateAvailability(in: sidecar.mediaRefs, matching: ref, result: result)
            sidecar.pinnedMedia = Self.updateAvailability(in: sidecar.pinnedMedia, matching: ref, result: result)
            sidecar.hiddenMedia = Self.updateAvailability(in: sidecar.hiddenMedia, matching: ref, result: result)
        }
    }

    public func addMediaToEntry(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try addMediaToEntry(ref, forEntryID: entry.entryID)
    }

    public func addMediaToEntry(_ ref: MediaRef, forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.mediaRefs = Self.merge(existing: sidecar.mediaRefs, incoming: [ref])
            let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
            if !sidecar.pinnedMedia.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                sidecar.pinnedMedia.append(canonicalRef)
            }
            sidecar.hiddenMedia.removeAll { $0.representsSameMedia(as: canonicalRef) }
        }
    }

    public func addMediaToEntry(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try addMediaToEntry(refs, forEntryID: entry.entryID)
    }

    public func addMediaToEntry(_ refs: [MediaRef], forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.mediaRefs = Self.merge(existing: sidecar.mediaRefs, incoming: refs)
            let keys = Set(refs.map(\.stableKey))
            for ref in refs {
                let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
                if !sidecar.pinnedMedia.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                    sidecar.pinnedMedia.append(canonicalRef)
                }
            }
            sidecar.hiddenMedia.removeAll { hiddenRef in
                refs.contains { hiddenRef.representsSameMedia(as: $0) } || keys.contains(hiddenRef.stableKey)
            }
        }
    }

    public func removeMediaFromEntry(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try removeMediaFromEntry(ref, forEntryID: entry.entryID)
    }

    public func removeMediaFromEntry(_ ref: MediaRef, forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
            if !sidecar.hiddenMedia.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                sidecar.hiddenMedia.append(canonicalRef)
            }
            sidecar.pinnedMedia.removeAll { $0.representsSameMedia(as: canonicalRef) }
        }
    }

    public func removeMediaFromEntry(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try removeMediaFromEntry(refs, forEntryID: entry.entryID)
    }

    public func removeMediaFromEntry(_ refs: [MediaRef], forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            let keys = Set(refs.map(\.stableKey))
            for ref in refs {
                let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
                if !sidecar.hiddenMedia.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                    sidecar.hiddenMedia.append(canonicalRef)
                }
            }
            sidecar.pinnedMedia.removeAll { pinnedRef in
                refs.contains { pinnedRef.representsSameMedia(as: $0) } || keys.contains(pinnedRef.stableKey)
            }
        }
    }

    public func pin(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        try addMediaToEntry(ref, for: date)
    }

    public func pin(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        try addMediaToEntry(refs, for: date)
    }

    public func hide(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        try removeMediaFromEntry(ref, for: date)
    }

    public func hide(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        try removeMediaFromEntry(refs, for: date)
    }

    public func setStarred(_ isStarred: Bool, for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try setStarred(isStarred, forEntryID: entry.entryID)
    }

    public func setStarred(_ isStarred: Bool, forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.isStarred = isStarred
        }
    }

    public func moveEntry(from sourceDate: Date, to targetDate: Date) throws -> JournalEntry {
        try withIOLock {
            let sourceEntry = try loadEntryUnlocked(id: DateFormatting.dayString(from: sourceDate))
            return try moveEntryUnlocked(id: sourceEntry.entryID, to: targetDate)
        }
    }

    public func moveEntry(id entryID: String, to targetDate: Date) throws -> JournalEntry {
        try withIOLock {
            try moveEntryUnlocked(id: entryID, to: targetDate)
        }
    }

    private func moveEntryUnlocked(id entryID: String, to targetDate: Date) throws -> JournalEntry {
        let sourceEntry = try loadEntryUnlocked(id: entryID)
        let targetDay = DateFormatting.dayString(from: targetDate)
        guard sourceEntry.dateString != targetDay else {
            return sourceEntry
        }
        guard sourceEntry.hasUserVisibleContent else {
            throw JournalStoreError.entryNotFound(entryID)
        }

        let targetEntryID = availableEntryID(for: targetDay, preferredID: targetDay)
        var movedEntry = JournalEntry(date: targetDate, body: sourceEntry.body, sidecar: sourceEntry.sidecar, entryID: targetEntryID)
        movedEntry.entryID = targetEntryID
        movedEntry.sidecar.entryID = targetEntryID
        movedEntry.sidecar.date = targetDay
        let sourceMarkdown = markdownURL(for: sourceEntry.entryID)
        let sourceSidecar = sidecarURL(for: sourceEntry.entryID)
        let targetMarkdown = markdownURL(for: targetEntryID)
        let targetSidecar = sidecarURL(for: targetEntryID)

        return try withFileRollback(
            operationName: "Move entry \(sourceEntry.entryID) to \(targetEntryID)",
            urls: [
                sourceMarkdown,
                sourceSidecar,
                targetMarkdown,
                targetSidecar,
                entriesIndexURL(),
                trashedEntriesIndexURL(),
            ]
        ) {
            try saveUnlocked(movedEntry)
            try permanentlyDeleteUnlocked(id: sourceEntry.entryID)
            return try loadEntryUnlocked(id: targetEntryID)
        }
    }

    public func moveToTrash(date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try moveToTrash(id: entry.entryID)
    }

    public func moveToTrash(id entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.isTrashed = true
        } validate: { entry in
            guard entry.hasUserVisibleContent else {
                throw JournalStoreError.entryNotFound(entryID)
            }
        }
    }

    public func moveToTrash(ids entryIDs: [String]) throws -> [JournalEntry] {
        try withIOLock {
            let ids = orderedUniqueEntryIDs(entryIDs)
            let rollbackURLs = ids.map(sidecarURL(for:)) + [
                entriesIndexURL(),
                trashedEntriesIndexURL(),
            ]
            return try withFileRollback(
                operationName: "Move \(ids.count) entries to Trash",
                urls: rollbackURLs
            ) {
                try ids.map { try moveToTrash(id: $0) }
            }
        }
    }

    public func restoreFromTrash(date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try restoreFromTrash(id: entry.entryID)
    }

    public func restoreFromTrash(id entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            guard sidecar.isTrashed else { return }
            sidecar.isTrashed = false
        } validate: { entry in
            guard entry.hasUserVisibleContent else {
                throw JournalStoreError.entryNotFound(entryID)
            }
        }
    }

    public func restoreFromTrash(ids entryIDs: [String]) throws -> [JournalEntry] {
        try withIOLock {
            let ids = orderedUniqueEntryIDs(entryIDs)
            let rollbackURLs = ids.map(sidecarURL(for:)) + [
                entriesIndexURL(),
                trashedEntriesIndexURL(),
            ]
            return try withFileRollback(
                operationName: "Restore \(ids.count) entries from Trash",
                urls: rollbackURLs
            ) {
                try ids.map { try restoreFromTrash(id: $0) }
            }
        }
    }

    public func permanentlyDelete(date: Date) throws {
        let entry = try loadEntry(for: date)
        try permanentlyDelete(id: entry.entryID)
    }

    public func permanentlyDelete(id entryID: String) throws {
        try withIOLock {
            try permanentlyDeleteUnlocked(id: entryID)
        }
    }

    public func permanentlyDelete(ids entryIDs: [String]) throws {
        try withIOLock {
            let ids = orderedUniqueEntryIDs(entryIDs)
            let entryFiles = ids.flatMap { id in
                [markdownURL(for: id), sidecarURL(for: id)]
            }
            try withFileRollback(
                operationName: "Permanently delete \(ids.count) entries",
                urls: entryFiles + [entriesIndexURL(), trashedEntriesIndexURL()]
            ) {
                for entryID in ids {
                    try permanentlyDeleteUnlocked(id: entryID)
                }
            }
        }
    }

    private func permanentlyDeleteUnlocked(id entryID: String) throws {
        let fileID = normalizedEntryID(entryID)
        let markdown = markdownURL(for: fileID)
        let sidecar = sidecarURL(for: fileID)
        try withFileRollback(
            operationName: "Permanently delete entry \(fileID)",
            urls: [markdown, sidecar, entriesIndexURL(), trashedEntriesIndexURL()]
        ) {
            try removeRegularFile(at: markdown)
            try removeRegularFile(at: sidecar)
            try updateEntriesIndex(removing: fileID)
            try updateTrashIndex(removing: fileID)
        }
    }

    private func orderedUniqueEntryIDs(_ entryIDs: [String]) -> [String] {
        var seen: Set<String> = []
        return entryIDs
            .map(normalizedEntryID)
            .filter { seen.insert($0).inserted }
    }

    public func removeLinkedMediaRefs(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try removeLinkedMediaRefs(ref, forEntryID: entry.entryID)
    }

    public func removeLinkedMediaRefs(_ ref: MediaRef, forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            sidecar.pinnedMedia.removeAll { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
        }
    }

    public func removeLinkedMediaRefs(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try removeLinkedMediaRefs(refs, forEntryID: entry.entryID)
    }

    public func removeLinkedMediaRefs(_ refs: [MediaRef], forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            let keys = Set(refs.map(\.stableKey))
            sidecar.pinnedMedia.removeAll { pinnedRef in
                keys.contains(pinnedRef.stableKey) || refs.contains { pinnedRef.representsSameMedia(as: $0) }
            }
        }
    }

    public func restoreMediaToEntry(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try restoreMediaToEntry(ref, forEntryID: entry.entryID)
    }

    public func restoreMediaToEntry(_ ref: MediaRef, forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
            if !sidecar.mediaRefs.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                sidecar.mediaRefs.append(canonicalRef)
            }
            sidecar.hiddenMedia.removeAll { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
        }
    }

    public func restoreMediaToEntry(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        let entry = try loadEntry(for: date)
        return try restoreMediaToEntry(refs, forEntryID: entry.entryID)
    }

    public func restoreMediaToEntry(_ refs: [MediaRef], forEntryID entryID: String) throws -> JournalEntry {
        try updateSidecar(forEntryID: entryID) { sidecar in
            let keys = Set(refs.map(\.stableKey))
            for ref in refs {
                let canonicalRef = Self.canonicalRef(matching: ref, in: sidecar.mediaRefs)
                if !sidecar.mediaRefs.contains(where: { $0.representsSameMedia(as: canonicalRef) }) {
                    sidecar.mediaRefs.append(canonicalRef)
                }
            }
            sidecar.hiddenMedia.removeAll { hiddenRef in
                keys.contains(hiddenRef.stableKey) || refs.contains { hiddenRef.representsSameMedia(as: $0) }
            }
        }
    }

    public func unpin(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        try removeLinkedMediaRefs(ref, for: date)
    }

    public func unpin(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        try removeLinkedMediaRefs(refs, for: date)
    }

    public func unhide(_ ref: MediaRef, for date: Date) throws -> JournalEntry {
        try restoreMediaToEntry(ref, for: date)
    }

    public func unhide(_ refs: [MediaRef], for date: Date) throws -> JournalEntry {
        try restoreMediaToEntry(refs, for: date)
    }

    private func markdownURL(for dateString: String) -> URL {
        let fileID = normalizedEntryID(dateString)
        return dayDirectory(for: fileID).appendingPathComponent("\(fileID).md")
    }

    private func sidecarURL(for dateString: String) -> URL {
        let fileID = normalizedEntryID(dateString)
        return dayDirectory(for: fileID).appendingPathComponent("\(fileID).json")
    }

    private func requestUbiquitousEntryFilesIfNeeded(for entryID: String) {
        guard Self.isAppICloudContainerRoot(rootURL) else { return }
        try? fileManager.startDownloadingUbiquitousItem(at: markdownURL(for: entryID))
        try? fileManager.startDownloadingUbiquitousItem(at: sidecarURL(for: entryID))
    }

    private func shouldDeferEntriesDirectoryScan() -> Bool {
        Self.isAppICloudContainerRoot(rootURL) && !directoryExists(at: entriesRootURL())
    }

    private func shouldIgnoreICloudEnumerationError(_ error: Error) -> Bool {
        Self.isAppICloudContainerRoot(rootURL)
    }

    private func dayDirectory(for dateString: String) -> URL {
        let parts = dateString.split(separator: "-")
        let year = parts.indices.contains(0) ? String(parts[0]) : "unknown"
        let month = parts.indices.contains(1) ? String(parts[1]) : "unknown"
        return entriesRootURL()
            .appendingPathComponent(year, isDirectory: true)
            .appendingPathComponent(month, isDirectory: true)
    }

    private func atomicWrite(
        _ data: Data,
        to url: URL,
        invokeFaultInjector: Bool = true
    ) throws {
        if invokeFaultInjector {
            try faultInjector?(.beforeAtomicWrite(url))
        }
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = url.deletingLastPathComponent()
            .appendingPathComponent("\(url.lastPathComponent).localjournal-\(UUID().uuidString).tmp")
        do {
            try data.write(to: temporary)
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: url)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    private func removeRegularFile(at url: URL) throws {
        guard regularFileExists(at: url) else { return }
        try faultInjector?(.beforeRemove(url))
        try fileManager.removeItem(at: url)
    }

    private func loadIndexedEntryDates() throws -> [String]? {
        let url = entriesIndexURL()
        guard regularFileExists(at: url) else { return nil }
        let index = try decoder.decode(JournalEntriesIndex.self, from: Data(contentsOf: url))
        return index.dates
    }

    private func loadIndexedTrashDates() throws -> [String]? {
        let url = trashedEntriesIndexURL()
        guard regularFileExists(at: url) else { return nil }
        let index = try decoder.decode(JournalEntriesIndex.self, from: Data(contentsOf: url))
        return index.dates
    }

    private func saveEntriesIndex(_ dates: [String]) throws {
        let cleaned = cleanedIndexEntryIDs(dates)
        try atomicWrite(encoder.encode(JournalEntriesIndex(dates: cleaned)), to: entriesIndexURL())
    }

    private func updateEntriesIndex(adding dateString: String) throws {
        var dates = (try? loadIndexedEntryDates()) ?? []
        dates.append(dateString)
        try saveEntriesIndex(dates)
    }

    private func updateEntriesIndex(removing dateString: String) throws {
        var dates = (try? loadIndexedEntryDates()) ?? []
        dates.removeAll { $0 == dateString }
        try saveEntriesIndex(dates)
    }

    private func saveTrashIndex(_ dates: [String]) throws {
        let cleaned = cleanedIndexEntryIDs(dates)
        try atomicWrite(encoder.encode(JournalEntriesIndex(dates: cleaned)), to: trashedEntriesIndexURL())
    }

    private func repairEntriesIndexIfNeeded(with entryIDs: [String]) {
        let repaired = cleanedIndexEntryIDs(entryIDs)
        let current = cleanedIndexEntryIDs((try? loadIndexedEntryDates()) ?? [])
        guard repaired != current else { return }
        try? saveEntriesIndex(repaired)
    }

    private func repairTrashIndexIfNeeded(with entryIDs: [String]) {
        let repaired = cleanedIndexEntryIDs(entryIDs)
        let current = cleanedIndexEntryIDs((try? loadIndexedTrashDates()) ?? [])
        guard repaired != current else { return }
        try? saveTrashIndex(repaired)
    }

    private func cleanedIndexEntryIDs(_ entryIDs: [String]) -> [String] {
        Array(Set(entryIDs.map(normalizedEntryID).filter(Self.isEntryFileID))).sorted(by: >)
    }

    private func updateTrashIndex(adding dateString: String) throws {
        var dates = (try? loadIndexedTrashDates()) ?? []
        dates.append(dateString)
        try saveTrashIndex(dates)
    }

    private func updateTrashIndex(removing dateString: String) throws {
        var dates = (try? loadIndexedTrashDates()) ?? []
        dates.removeAll { $0 == dateString }
        try saveTrashIndex(dates)
    }

    private func fileState(for url: URL) -> (modificationDate: Date?, size: Int64?) {
        guard let info = statInfo(for: url) else {
            return (nil, nil)
        }
        let seconds = TimeInterval(info.st_mtimespec.tv_sec)
        let nanoseconds = TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (Date(timeIntervalSince1970: seconds + nanoseconds), Int64(info.st_size))
    }

    private func contentDigest(for url: URL) -> String? {
        guard regularFileExists(at: url),
              let data = try? Data(contentsOf: url)
        else {
            return nil
        }
        guard !data.isEmpty else {
            return nil
        }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private func regularFileExists(at url: URL) -> Bool {
        guard let info = statInfo(for: url) else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    private func directoryExists(at url: URL) -> Bool {
        guard let info = statInfo(for: url) else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    private func statInfo(for url: URL) -> stat? {
        var info = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return stat(path, &info)
        }
        return result == 0 ? info : nil
    }

    private static func merge(existing: [MediaRef], incoming: [MediaRef]) -> [MediaRef] {
        var merged = existing
        for ref in incoming {
            if let index = merged.firstIndex(where: { $0.representsSameMedia(as: ref) }) {
                merged[index] = merged[index].mergedPreferringCurrentDeviceData(with: ref)
            } else {
                merged.append(ref)
            }
        }
        return merged
    }

    private static func refreshOrganizedRefs(_ organizedRefs: [MediaRef], from canonicalRefs: [MediaRef]) -> [MediaRef] {
        organizedRefs.map { organized in
            canonicalRefs.first { $0.representsSameMedia(as: organized) } ?? organized
        }
    }

    private static func updateAvailability(
        in refs: [MediaRef],
        matching ref: MediaRef,
        result: MediaAvailabilityResult
    ) -> [MediaRef] {
        refs.map { current in
            guard current.representsSameMedia(as: ref) else { return current }
            return current.withAvailability(result)
        }
    }

    private static func canonicalRef(matching ref: MediaRef, in refs: [MediaRef]) -> MediaRef {
        refs.first { $0.representsSameMedia(as: ref) } ?? ref
    }

    private func normalizedEntryID(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let day = Self.dayString(fromEntryID: trimmed) else { return trimmed }
        if trimmed.count == 10 {
            return day
        }
        return trimmed
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
    }

    private func availableEntryID(for day: String, preferredID: String? = nil) -> String {
        let preferred = preferredID.map(normalizedEntryID) ?? day
        if !regularFileExists(at: markdownURL(for: preferred)) && !regularFileExists(at: sidecarURL(for: preferred)) {
            return preferred
        }

        var candidate = "\(day)-\(Self.entryIDTimestampFormatter.string(from: Date()))-\(UUID().uuidString.prefix(8))"
        while regularFileExists(at: markdownURL(for: candidate)) || regularFileExists(at: sidecarURL(for: candidate)) {
            candidate = "\(day)-\(Self.entryIDTimestampFormatter.string(from: Date()))-\(UUID().uuidString.prefix(8))"
        }
        return candidate
    }

    private static func dayString(fromEntryID value: String) -> String? {
        guard value.count >= 10 else { return nil }
        let day = String(value.prefix(10))
        guard isCanonicalDayFileName(day) else { return nil }
        return day
    }

    private static func isEntryFileID(_ value: String) -> Bool {
        guard let day = dayString(fromEntryID: value), DateFormatting.day(from: day) != nil else {
            return false
        }
        if value == day { return true }
        guard value.hasPrefix("\(day)-"), !value.contains("-conflict-") else {
            return false
        }
        return value.dropFirst(11).allSatisfy { character in
            character.isLetter || character.isNumber || character == "-"
        }
    }

    private static func isCanonicalDayFileName(_ value: String) -> Bool {
        guard value.count == 10 else { return false }
        let characters = Array(value)
        guard characters[4] == "-", characters[7] == "-" else { return false }
        return characters.enumerated().allSatisfy { index, character in
            index == 4 || index == 7 || character.isNumber
        }
    }

    private static func sortEntries(_ lhs: JournalEntry, _ rhs: JournalEntry) -> Bool {
        if lhs.date != rhs.date {
            return lhs.date > rhs.date
        }
        // Same-day rows must not jump around when selection, autosave, media refresh,
        // or iCloud hydration touches updatedAt. The entry ID is the stable order key.
        return lhs.entryID > rhs.entryID
    }

    private static let entryIDTimestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HHmmss"
        return formatter
    }()

    private static func sortLocationNames(_ lhs: JournalLocationName, _ rhs: JournalLocationName) -> Bool {
        let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameOrder == .orderedSame {
            return lhs.clusterKey < rhs.clusterKey
        }
        return nameOrder == .orderedAscending
    }
}

/// Size and modification time of one entry file as this device sees it.
public struct JournalEntryFileStamp: Equatable, Sendable {
    public var byteCount: Int64
    public var modifiedAt: TimeInterval

    public init(byteCount: Int64, modifiedAt: TimeInterval) {
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
    }
}

/// Stamps of every entry file, keyed by path below `entries/`.
///
/// The Mac has no streaming iCloud receiver. Comparing two of these is how
/// it notices another device's changes (iCloud updates a file's size and
/// date even before downloading its bytes) without re-reading every entry.
public struct JournalEntryTreeStamps: Equatable, Sendable {
    public var files: [String: JournalEntryFileStamp]

    public init(files: [String: JournalEntryFileStamp] = [:]) {
        self.files = files
    }
}

extension JournalStore {
    /// Stamps every entry pair file (and iCloud placeholder) under `rootURL`.
    /// nil when the entries folder exists but cannot be listed.
    public static func entryTreeStamps(rootURL: URL) -> JournalEntryTreeStamps? {
        let entriesRoot = rootURL
            .appendingPathComponent("entries", isDirectory: true)
            .standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: entriesRoot.path,
            isDirectory: &isDirectory
        ) else {
            return JournalEntryTreeStamps()
        }
        guard isDirectory.boolValue,
              let enumerator = FileManager.default.enumerator(
                at: entriesRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.producesRelativePathURLs]
              )
        else { return nil }
        var files: [String: JournalEntryFileStamp] = [:]
        for case let url as URL in enumerator {
            guard isEntryTreeFileName(url.lastPathComponent),
                  let stamp = entryFileStamp(at: url.absoluteURL)
            else { continue }
            files[url.relativePath] = stamp
        }
        return JournalEntryTreeStamps(files: files)
    }

    public func entryTreeStamps() -> JournalEntryTreeStamps? {
        Self.entryTreeStamps(rootURL: rootURL)
    }

    /// `stamps` with these entries' files re-read, after this device wrote
    /// them itself, so its own saves do not look like another device's.
    public func entryTreeStamps(
        _ stamps: JournalEntryTreeStamps,
        refreshingStorageIDs storageIDs: some Sequence<String>
    ) -> JournalEntryTreeStamps {
        let entriesRoot = entriesRootURL().standardizedFileURL
        var refreshed = stamps
        for storageID in storageIDs {
            for url in [
                markdownURL(forEntryID: storageID),
                sidecarURL(forEntryID: storageID),
            ] {
                guard let relativePath = Self.entryTreeRelativePath(
                    of: url,
                    in: entriesRoot
                ) else { continue }
                refreshed.files[relativePath] = Self.entryFileStamp(at: url)
            }
        }
        return refreshed
    }

    private static func isEntryTreeFileName(_ name: String) -> Bool {
        if name.hasPrefix(".") {
            // Only iCloud's not-yet-downloaded placeholders; never temp files.
            return name.hasSuffix(".md.icloud") || name.hasSuffix(".json.icloud")
        }
        return name.hasSuffix(".md") || name.hasSuffix(".json")
    }

    private static func entryTreeRelativePath(of url: URL, in entriesRoot: URL) -> String? {
        let path = url.standardizedFileURL.path
        let prefix = entriesRoot.path.hasSuffix("/") ? entriesRoot.path : entriesRoot.path + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }

    private static func entryFileStamp(at url: URL) -> JournalEntryFileStamp? {
        var info = stat()
        let result: Int32 = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return -1 }
            return lstat(path, &info)
        }
        guard result == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return JournalEntryFileStamp(
            byteCount: Int64(info.st_size),
            modifiedAt: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        )
    }
}
