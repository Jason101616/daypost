import Darwin
import Foundation

/// Read-only persistence adapter used to shadow the legacy `JournalStore`
/// loader. It intentionally has no write, repair, download, or recovery API.
public struct JournalPersistence: Sendable {
    public let rootURL: URL
    private let fileSystem: any JournalFileSystem
    private let snapshotCache: SnapshotReadCache?

    public init(
        rootURL: URL,
        fileSystem: any JournalFileSystem = POSIXJournalFileSystem()
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.fileSystem = fileSystem
        // Custom filesystems are used for fault injection and may intentionally
        // report state that differs from POSIX metadata. Never let the fast path
        // bypass those semantics.
        self.snapshotCache = fileSystem is POSIXJournalFileSystem
            ? SnapshotReadCache()
            : nil
    }

    public func snapshot() throws -> JournalSnapshot {
        let signpostID = JournalPerformanceTelemetry.signposter.makeSignpostID()
        let interval = JournalPerformanceTelemetry.signposter.beginInterval(
            "JournalSnapshot",
            id: signpostID
        )
        let started = ContinuousClock.now
        do {
            let snapshot = try buildSnapshot()
            JournalPerformanceTelemetry.signposter.endInterval(
                "JournalSnapshot",
                interval,
                "active=\(snapshot.active.count) trash=\(snapshot.trash.count) issues=\(snapshot.issues.count)"
            )
            JournalPerformanceTelemetry.logger.debug(
                "journal_snapshot active=\(snapshot.active.count, privacy: .public) trash=\(snapshot.trash.count, privacy: .public) issues=\(snapshot.issues.count, privacy: .public) latency_ms=\(JournalPerformanceTelemetry.milliseconds(from: started), privacy: .public)"
            )
            return snapshot
        } catch {
            JournalPerformanceTelemetry.signposter.endInterval(
                "JournalSnapshot",
                interval,
                "failed=1"
            )
            JournalPerformanceTelemetry.logger.error(
                "journal_snapshot failed=1 latency_ms=\(JournalPerformanceTelemetry.milliseconds(from: started), privacy: .public)"
            )
            throw error
        }
    }

    /// Reads and authenticates one canonical Markdown/sidecar pair without
    /// enumerating the rest of the repository. This is the receive-side fast
    /// path for File Provider materialization events.
    public func entry(locator: StorageLocator) throws -> VersionedEntry {
        // Bind the descriptor-rooted filesystem to the journal root before
        // opening either descendant. A targeted read deliberately skips root
        // enumeration, but it must retain the same root identity guarantees as
        // a full snapshot.
        guard try rootItemType() == .directory else {
            throw JournalRepositoryError.rootUnavailable
        }
        let parts = locator.dateString.split(separator: "-")
        guard parts.count == 3 else {
            throw JournalIssue(
                entryID: nil,
                kind: .identityMismatch,
                component: .identity
            )
        }
        let directory = rootURL
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(String(parts[0]), isDirectory: true)
            .appendingPathComponent(String(parts[1]), isDirectory: true)
        let basename = locator.storageBasename
        let pair = PairURLs(
            locator: locator,
            markdownURL: directory.appendingPathComponent("\(basename).md"),
            sidecarURL: directory.appendingPathComponent("\(basename).json"),
            hasDuplicateMarkdown: false,
            hasDuplicateSidecar: false
        )
        switch readUsingCache(pair) {
        case .success(let candidate):
            return candidate.entry
        case .failure(let issue):
            throw issue
        }
    }

    private func buildSnapshot() throws -> JournalSnapshot {
        guard try rootItemType() == .directory else {
            throw JournalRepositoryError.rootUnavailable
        }
        do {
            _ = try fileSystem.contentsOfDirectory(at: rootURL)
        } catch {
            throw JournalRepositoryError.rootUnavailable
        }

        var issues = indexIssues()
        let entriesRoot = rootURL.appendingPathComponent("entries", isDirectory: true)
        let entriesRootType: JournalFileSystemItemType
        do {
            entriesRootType = try fileSystem.itemType(at: entriesRoot)
        } catch {
            throw JournalRepositoryError.rootUnavailable
        }
        if entriesRootType == .missing {
            return JournalSnapshot(active: [], trash: [], issues: normalizedIssues(issues))
        }
        guard entriesRootType == .directory else {
            throw JournalRepositoryError.rootUnavailable
        }

        let yearURLs: [URL]
        do {
            yearURLs = try fileSystem.contentsOfDirectory(at: entriesRoot)
        } catch {
            throw JournalRepositoryError.rootUnavailable
        }

        var pairs: [StorageLocator: PairURLs] = [:]
        for yearURL in yearURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let year = yearURL.lastPathComponent
            guard isCanonicalYear(year) else {
                if !year.hasPrefix(".") {
                    issues.append(
                        JournalIssue(
                            entryID: redactedDiagnosticID(for: year),
                            kind: .unrecognizedJournalData,
                            component: .root
                        )
                    )
                }
                continue
            }
            guard directoryType(at: yearURL, issues: &issues) else { continue }

            let monthURLs: [URL]
            do {
                monthURLs = try fileSystem.contentsOfDirectory(at: yearURL)
            } catch {
                issues.append(unavailableIssue(component: .root, error: error))
                continue
            }
            for monthURL in monthURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let month = monthURL.lastPathComponent
                guard isCanonicalMonth(month) else {
                    if !month.hasPrefix(".") {
                        issues.append(
                            JournalIssue(
                                entryID: redactedDiagnosticID(for: "\(year)/\(month)"),
                                kind: .unrecognizedJournalData,
                                component: .root
                            )
                        )
                    }
                    continue
                }
                guard directoryType(at: monthURL, issues: &issues) else { continue }

                let fileURLs: [URL]
                do {
                    fileURLs = try fileSystem.contentsOfDirectory(at: monthURL)
                } catch {
                    issues.append(unavailableIssue(component: .root, error: error))
                    continue
                }
                collectPairs(
                    from: fileURLs,
                    expectedYear: year,
                    expectedMonth: month,
                    into: &pairs,
                    issues: &issues
                )
            }
        }

        var candidates: [ReadCandidate] = []
        var observedLocators: Set<StorageLocator> = []
        for pair in pairs.values.sorted(by: {
            $0.locator.storageBasename < $1.locator.storageBasename
        }) {
            observedLocators.insert(pair.locator)
            switch readUsingCache(pair) {
            case let .success(candidate):
                candidates.append(candidate)
            case let .failure(issue):
                issues.append(issue)
            }
        }
        snapshotCache?.retainOnly(observedLocators)

        var active: [VersionedEntry] = []
        var trash: [VersionedEntry] = []
        for group in Dictionary(grouping: candidates, by: { $0.entry.id }).values {
            guard group.count == 1, let candidate = group.first else {
                issues.append(
                    JournalIssue(
                        entryID: group.first?.entry.id,
                        kind: .duplicateLogicalEntryID,
                        component: .identity
                    )
                )
                continue
            }
            if candidate.isTrashed {
                trash.append(candidate.entry)
            } else {
                active.append(candidate.entry)
            }
        }

        active.sort(by: entrySort)
        trash.sort(by: entrySort)
        return JournalSnapshot(
            active: active,
            trash: trash,
            issues: normalizedIssues(issues)
        )
    }

    private struct PairURLs: Sendable {
        var locator: StorageLocator
        var markdownURL: URL?
        var sidecarURL: URL?
        var hasDuplicateMarkdown: Bool
        var hasDuplicateSidecar: Bool
    }

    private struct ReadCandidate: Sendable {
        var entry: VersionedEntry
        var isTrashed: Bool
    }

    private struct FileFingerprint: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
        var changedSeconds: Int64
        var changedNanoseconds: Int64

        init?(url: URL) {
            var metadata = stat()
            guard lstat(url.path, &metadata) == 0,
                  metadata.st_mode & S_IFMT == S_IFREG else { return nil }
            device = UInt64(metadata.st_dev)
            inode = UInt64(metadata.st_ino)
            size = Int64(metadata.st_size)
            modifiedSeconds = Int64(metadata.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(metadata.st_mtimespec.tv_nsec)
            changedSeconds = Int64(metadata.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(metadata.st_ctimespec.tv_nsec)
        }
    }

    private struct CachedRead: Sendable {
        var markdown: FileFingerprint
        var sidecar: FileFingerprint
        var candidate: ReadCandidate
    }

    private final class SnapshotReadCache: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [StorageLocator: CachedRead] = [:]

        func value(
            for locator: StorageLocator,
            markdown: FileFingerprint,
            sidecar: FileFingerprint
        ) -> ReadCandidate? {
            lock.withLock {
                guard let cached = values[locator],
                      cached.markdown == markdown,
                      cached.sidecar == sidecar else { return nil }
                return cached.candidate
            }
        }

        func store(
            _ candidate: ReadCandidate,
            for locator: StorageLocator,
            markdown: FileFingerprint,
            sidecar: FileFingerprint
        ) {
            lock.withLock {
                values[locator] = CachedRead(
                    markdown: markdown,
                    sidecar: sidecar,
                    candidate: candidate
                )
            }
        }

        func retainOnly(_ locators: Set<StorageLocator>) {
            lock.withLock {
                values = values.filter { locators.contains($0.key) }
            }
        }
    }

    private struct EntriesIndexCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }
    }

    private struct EntriesIndex: Decodable {
        var dates: [String]

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: EntriesIndexCodingKey.self)
            guard Set(container.allKeys.map(\.stringValue)) == ["dates"],
                  let datesKey = EntriesIndexCodingKey(stringValue: "dates") else {
                throw IndexValidationError.invalidIndexShape
            }
            self.dates = try container.decode([String].self, forKey: datesKey)
        }
    }

    private func rootItemType() throws -> JournalFileSystemItemType {
        do {
            return try fileSystem.itemType(at: rootURL)
        } catch {
            throw JournalRepositoryError.rootUnavailable
        }
    }

    private func directoryType(
        at url: URL,
        issues: inout [JournalIssue]
    ) -> Bool {
        do {
            guard try fileSystem.itemType(at: url) == .directory else {
                issues.append(
                    JournalIssue(
                        entryID: nil,
                        kind: .temporarilyUnavailable,
                        component: .root
                    )
                )
                return false
            }
            return true
        } catch {
            issues.append(unavailableIssue(component: .root, error: error))
            return false
        }
    }

    private func collectPairs(
        from fileURLs: [URL],
        expectedYear: String,
        expectedMonth: String,
        into pairs: inout [StorageLocator: PairURLs],
        issues: inout [JournalIssue]
    ) {
        for fileURL in fileURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let pathExtension = fileURL.pathExtension.lowercased()
            guard pathExtension == "md" || pathExtension == "json" else { continue }
            let basename = fileURL.deletingPathExtension().lastPathComponent
            if isConflictOrDuplicateCopy(fileURL) {
                issues.append(
                    JournalIssue(
                        entryID: redactedDiagnosticID(for: basename),
                        kind: .conflictCopyDetected,
                        component: .identity
                    )
                )
                continue
            }
            guard let locator = try? StorageLocator(legacyStorageBasename: basename) else {
                if !isExplicitlyIgnoredEntryAccessory(fileURL) {
                    issues.append(
                        JournalIssue(
                            entryID: redactedDiagnosticID(for: basename),
                            kind: .identityMismatch,
                            component: .identity
                        )
                    )
                }
                continue
            }
            guard locator.dateString.hasPrefix("\(expectedYear)-\(expectedMonth)-") else {
                issues.append(
                    JournalIssue(
                        entryID: try? EntryID.deterministicLegacy(storageBasename: basename),
                        kind: .identityMismatch,
                        component: .identity
                    )
                )
                continue
            }

            var pair = pairs[locator] ?? PairURLs(
                locator: locator,
                markdownURL: nil,
                sidecarURL: nil,
                hasDuplicateMarkdown: false,
                hasDuplicateSidecar: false
            )
            if pathExtension == "md" {
                if pair.markdownURL == nil {
                    pair.markdownURL = fileURL
                } else {
                    pair.hasDuplicateMarkdown = true
                }
            } else {
                if pair.sidecarURL == nil {
                    pair.sidecarURL = fileURL
                } else {
                    pair.hasDuplicateSidecar = true
                }
            }
            pairs[locator] = pair
        }
    }

    private func read(_ pair: PairURLs) -> Result<ReadCandidate, JournalIssue> {
        let fallbackID = try? EntryID.deterministicLegacy(
            storageBasename: pair.locator.storageBasename
        )
        guard !pair.hasDuplicateMarkdown, !pair.hasDuplicateSidecar else {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .duplicateLogicalEntryID,
                    component: .identity
                )
            )
        }
        guard let markdownURL = pair.markdownURL else {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .missingMarkdown,
                    component: .markdown
                )
            )
        }
        if let issue = regularFileIssue(
            at: markdownURL,
            entryID: fallbackID,
            missingKind: .missingMarkdown,
            component: .markdown
        ) {
            return .failure(issue)
        }
        guard let sidecarURL = pair.sidecarURL else {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .missingSidecar,
                    component: .sidecar
                )
            )
        }
        if let issue = regularFileIssue(
            at: sidecarURL,
            entryID: fallbackID,
            missingKind: .missingSidecar,
            component: .sidecar
        ) {
            return .failure(issue)
        }

        let markdownData: Data
        let sidecarData: Data
        do {
            markdownData = try fileSystem.readRegularFile(at: markdownURL)
        } catch {
            return .failure(unavailableIssue(entryID: fallbackID, component: .markdown, error: error))
        }
        do {
            sidecarData = try fileSystem.readRegularFile(at: sidecarURL)
        } catch {
            return .failure(unavailableIssue(entryID: fallbackID, component: .sidecar, error: error))
        }
        // Another device's deletion caught mid-publication: the entry is
        // going away, and its pulse bytes are never entry content.
        if JournalDeletionPulse.isPulse(markdownData) {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .temporarilyUnavailable,
                    component: .markdown
                )
            )
        }
        if JournalDeletionPulse.isPulse(sidecarData) {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .temporarilyUnavailable,
                    component: .sidecar
                )
            )
        }

        let sidecar: JournalSidecar
        switch JournalDiagnosticDecoder.sidecar(sidecarData, entryID: fallbackID) {
        case let .success(value):
            sidecar = value
        case let .failure(issue):
            return .failure(issue)
        }

        let logicalEntryID: EntryID
        do {
            logicalEntryID = try sidecar.resolvedLogicalEntryID(for: pair.locator)
        } catch {
            return .failure(
                JournalIssue(
                    entryID: fallbackID,
                    kind: .identityMismatch,
                    component: .identity
                )
            )
        }

        let persistedStorageID = sidecar.entryID.trimmingCharacters(in: .whitespacesAndNewlines)
        let storageIDMatches = persistedStorageID.isEmpty
            ? sidecar.revision.isLegacy
            : persistedStorageID == pair.locator.storageBasename
        guard storageIDMatches, sidecar.date == pair.locator.dateString else {
            return .failure(
                JournalIssue(
                    entryID: logicalEntryID,
                    kind: .identityMismatch,
                    component: .identity
                )
            )
        }

        let decodedMarkdown: DecodedJournalMarkdown
        switch JournalDiagnosticDecoder.markdown(
            markdownData,
            entryID: logicalEntryID,
            expectedRevision: sidecar.revision,
            expectedBodyDigest: sidecar.markdownBodyDigest,
            expectedMarkerEntryID: sidecar.revision.isLegacy ? nil : logicalEntryID
        ) {
        case let .success(value):
            decodedMarkdown = value
        case let .failure(issue):
            return .failure(issue)
        }

        let pairDigest = Self.pairDigest(
            markdownData: markdownData,
            sidecarData: sidecarData
        )
        let compareAndSaveRevision: Revision
        if sidecar.revision.isLegacy {
            do {
                compareAndSaveRevision = try .legacy(
                    entryID: logicalEntryID,
                    locator: pair.locator,
                    observedDigest: pairDigest
                )
            } catch {
                return .failure(
                    JournalIssue(
                        entryID: logicalEntryID,
                        kind: .revisionMismatch,
                        component: .revision
                    )
                )
            }
        } else {
            do {
                compareAndSaveRevision = try Revision(
                    entryID: logicalEntryID,
                    locator: pair.locator,
                    persistedRevision: sidecar.revision,
                    observedDigest: pairDigest
                )
            } catch {
                return .failure(
                    JournalIssue(
                        entryID: logicalEntryID,
                        kind: .revisionMismatch,
                        component: .revision
                    )
                )
            }
        }

        guard let date = DateFormatting.day(from: pair.locator.dateString) else {
            return .failure(
                JournalIssue(
                    entryID: logicalEntryID,
                    kind: .identityMismatch,
                    component: .identity
                )
            )
        }
        let entry = JournalEntry(
            date: date,
            body: decodedMarkdown.body,
            sidecar: sidecar,
            entryID: pair.locator.storageBasename
        )
        return .success(
            ReadCandidate(
                entry: VersionedEntry(
                    id: logicalEntryID,
                    entry: entry,
                    revision: compareAndSaveRevision,
                    locator: pair.locator
                ),
                isTrashed: sidecar.isTrashed
            )
        )
    }

    private func readUsingCache(
        _ pair: PairURLs
    ) -> Result<ReadCandidate, JournalIssue> {
        guard let snapshotCache,
              let markdownURL = pair.markdownURL,
              let sidecarURL = pair.sidecarURL,
              !pair.hasDuplicateMarkdown,
              !pair.hasDuplicateSidecar,
              let markdown = FileFingerprint(url: markdownURL),
              let sidecar = FileFingerprint(url: sidecarURL) else {
            return read(pair)
        }
        if let cached = snapshotCache.value(
            for: pair.locator,
            markdown: markdown,
            sidecar: sidecar
        ) {
            return .success(cached)
        }
        let result = read(pair)
        if case .success(let candidate) = result {
            snapshotCache.store(
                candidate,
                for: pair.locator,
                markdown: markdown,
                sidecar: sidecar
            )
        }
        return result
    }

    private func regularFileIssue(
        at url: URL,
        entryID: EntryID?,
        missingKind: JournalIssue.Kind,
        component: JournalIssue.Component
    ) -> JournalIssue? {
        do {
            switch try fileSystem.itemType(at: url) {
            case .regularFile:
                return nil
            case .missing:
                return JournalIssue(
                    entryID: entryID,
                    kind: missingKind,
                    component: component
                )
            default:
                return JournalIssue(
                    entryID: entryID,
                    kind: .identityMismatch,
                    component: .identity
                )
            }
        } catch {
            return unavailableIssue(
                entryID: entryID,
                component: component,
                error: error
            )
        }
    }

    private func indexIssues() -> [JournalIssue] {
        var issues: [JournalIssue] = []
        for name in ["entries-index.json", "trashed-entries-index.json"] {
            let url = rootURL.appendingPathComponent(name)
            let itemType: JournalFileSystemItemType
            do {
                itemType = try fileSystem.itemType(at: url)
            } catch {
                issues.append(unavailableIssue(component: .index, error: error))
                continue
            }
            if itemType == .missing { continue }
            guard itemType == .regularFile else {
                issues.append(
                    JournalIssue(entryID: nil, kind: .corruptIndex, component: .index)
                )
                continue
            }
            do {
                let data = try fileSystem.readRegularFile(at: url)
                let index = try JSONDecoder().decode(EntriesIndex.self, from: data)
                guard index.dates.allSatisfy({
                    (try? StorageLocator(legacyStorageBasename: $0)) != nil
                }) else {
                    throw IndexValidationError.invalidEntryID
                }
            } catch let error as JournalFileSystemError {
                issues.append(unavailableIssue(component: .index, error: error))
            } catch {
                issues.append(
                    JournalIssue(entryID: nil, kind: .corruptIndex, component: .index)
                )
            }
        }
        return issues
    }

    private enum IndexValidationError: Error {
        case invalidEntryID
        case invalidIndexShape
    }

    private func unavailableIssue(
        entryID: EntryID? = nil,
        component: JournalIssue.Component,
        error: Error
    ) -> JournalIssue {
        let kind: JournalIssue.Kind
        if let fileSystemError = error as? JournalFileSystemError,
           case let .posix(_, _, code) = fileSystemError,
           code == EACCES || code == EPERM {
            kind = .permissionDenied
        } else {
            kind = .temporarilyUnavailable
        }
        return JournalIssue(entryID: entryID, kind: kind, component: component)
    }

    private func normalizedIssues(_ issues: [JournalIssue]) -> [JournalIssue] {
        var seen: Set<String> = []
        return issues
            .sorted(by: { $0.id < $1.id })
            .filter { seen.insert($0.id).inserted }
    }

    private func entrySort(_ lhs: VersionedEntry, _ rhs: VersionedEntry) -> Bool {
        if lhs.entry.date != rhs.entry.date {
            return lhs.entry.date > rhs.entry.date
        }
        return lhs.locator.storageBasename > rhs.locator.storageBasename
    }

    private static func pairDigest(markdownData: Data, sidecarData: Data) -> String {
        var combined = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdownData.count, to: &combined)
        combined.append(markdownData)
        appendLength(sidecarData.count, to: &combined)
        combined.append(sidecarData)
        return JournalMarkdownCodec.bodyDigest(for: combined)
    }

    private static func appendLength(_ count: Int, to data: inout Data) {
        var length = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
    }

    private func isCanonicalYear(_ value: String) -> Bool {
        value.count == 4 && value.allSatisfy(\.isNumber)
    }

    private func isCanonicalMonth(_ value: String) -> Bool {
        guard value.count == 2,
              value.allSatisfy(\.isNumber),
              let month = Int(value)
        else { return false }
        return (1...12).contains(month)
    }

    /// Hidden Markdown/JSON files are filesystem accessories. Conflict drafts
    /// and iCloud's numbered copies are handled separately as visible typed
    /// diagnostics, never silently discarded.
    private func isExplicitlyIgnoredEntryAccessory(_ url: URL) -> Bool {
        url.lastPathComponent.hasPrefix(".")
    }

    private func isConflictOrDuplicateCopy(_ url: URL) -> Bool {
        let filename = url.lastPathComponent
        let lowercaseName = filename.lowercased()
        if lowercaseName.contains("-conflict-")
            || lowercaseName.contains("conflicted copy") {
            return true
        }

        let stem = url.deletingPathExtension().lastPathComponent
        guard let separator = stem.lastIndex(of: " ") else { return false }
        let suffix = stem[stem.index(after: separator)...]
        return suffix.count > 0 && suffix.allSatisfy(\.isNumber)
    }

    /// Produces an opaque, process-stable correlation key without placing a
    /// filename or path in the diagnostic payload. The ephemeral salt prevents
    /// the small legacy date namespace from being brute-forced across logs.
    private func redactedDiagnosticID(for filename: String) -> EntryID? {
        let source = Data(
            "LocalJournalDiagnosticIDV2\0\(Self.diagnosticSalt)\0\(filename)".utf8
        )
        let digest = JournalMarkdownCodec.bodyDigest(for: source)
        guard digest.count >= 32 else { return nil }
        let prefix = String(digest.prefix(32))
        let uuidString = [
            prefix.prefix(8),
            prefix.dropFirst(8).prefix(4),
            prefix.dropFirst(12).prefix(4),
            prefix.dropFirst(16).prefix(4),
            prefix.dropFirst(20).prefix(12),
        ].map(String.init).joined(separator: "-")
        guard let uuid = UUID(uuidString: uuidString) else { return nil }
        return EntryID(rawValue: uuid)
    }

    private static let diagnosticSalt = UUID().uuidString
}
