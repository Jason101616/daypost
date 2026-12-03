import CryptoKit
import Darwin
import Foundation

public struct JournalConflictArtifactID: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { "<conflict-artifact>" }
    public var debugDescription: String { description }
}

public struct JournalConflictOccurrenceToken: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { "<conflict-occurrence>" }
    public var debugDescription: String { description }
}

public struct JournalConflictScanGeneration: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { "<conflict-scan-generation>" }
    public var debugDescription: String { description }
}

public enum JournalConflictCollection: String, Codable, CaseIterable, Hashable, Sendable {
    case entries
    case trash
}

public enum JournalConflictArtifactSource: String, Codable, Hashable, Sendable {
    case numberedCopy
    case conflictedCopy
}

public enum JournalConflictArtifactState: String, Codable, Hashable, Sendable {
    case ready
    case incompletePair
    case pairMismatch
    case malformed
    case permissionDenied
    case notDownloaded
    case temporarilyUnavailable
    case disappearedDuringScan
    case tooLarge
    case changedDuringScan
    case unsafeItem

    /// Compatibility alias retained for callers compiled against the initial
    /// read-only inbox prototype.
    public static var unavailable: Self { .temporarilyUnavailable }
}

public struct JournalConflictMetadataSummary: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var logicalDate: String
    public var isStarred: Bool
    public var isTrashed: Bool
    public var mediaReferenceCount: Int

    public init(
        logicalDate: String,
        isStarred: Bool,
        isTrashed: Bool,
        mediaReferenceCount: Int
    ) {
        self.logicalDate = logicalDate
        self.isStarred = isStarred
        self.isTrashed = isTrashed
        self.mediaReferenceCount = mediaReferenceCount
    }

    public var description: String { "<conflict-metadata>" }
    public var debugDescription: String { description }
}

public struct JournalConflictDiffContent: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var title: String
    public var body: String
    public var metadata: JournalConflictMetadataSummary

    public init(title: String, body: String, metadata: JournalConflictMetadataSummary) {
        self.title = title
        self.body = body
        self.metadata = metadata
    }

    public var description: String { "<conflict-diff-content>" }
    public var debugDescription: String { description }
}

public struct JournalConflictOccurrence: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var token: JournalConflictOccurrenceToken
    public var collection: JournalConflictCollection
    public var source: JournalConflictArtifactSource
    public var state: JournalConflictArtifactState

    public init(
        token: JournalConflictOccurrenceToken,
        collection: JournalConflictCollection,
        source: JournalConflictArtifactSource,
        state: JournalConflictArtifactState
    ) {
        self.token = token
        self.collection = collection
        self.source = source
        self.state = state
    }

    public var description: String { "<conflict-occurrence-state>" }
    public var debugDescription: String { description }
}

public struct JournalConflictArtifact: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var id: JournalConflictArtifactID
    public var logicalDate: String
    public var state: JournalConflictArtifactState
    public var sources: [JournalConflictArtifactSource]
    public var occurrences: [JournalConflictOccurrence]
    public var content: JournalConflictDiffContent?

    public var occurrenceCount: Int { occurrences.count }

    public init(
        id: JournalConflictArtifactID,
        logicalDate: String,
        state: JournalConflictArtifactState,
        sources: [JournalConflictArtifactSource],
        occurrences: [JournalConflictOccurrence],
        content: JournalConflictDiffContent?
    ) {
        self.id = id
        self.logicalDate = logicalDate
        self.state = state
        self.sources = sources
        self.occurrences = occurrences
        self.content = content
    }

    public var description: String { "<conflict-artifact-state>" }
    public var debugDescription: String { description }
}

public enum JournalConflictInboxIssueKind: String, Codable, Hashable, Sendable {
    case unsafeNamespace
    case malformedNamespace
    case partialCoverage
}

public struct JournalConflictInboxIssue: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var collection: JournalConflictCollection
    public var kind: JournalConflictInboxIssueKind

    public init(collection: JournalConflictCollection, kind: JournalConflictInboxIssueKind) {
        self.collection = collection
        self.kind = kind
    }

    public var description: String { "<conflict-inbox-issue>" }
    public var debugDescription: String { description }
}

public struct JournalConflictInboxCoverage: Equatable, Sendable {
    public var scannedCollections: [JournalConflictCollection]
    public var isComplete: Bool

    public init(scannedCollections: [JournalConflictCollection], isComplete: Bool) {
        self.scannedCollections = scannedCollections
        self.isComplete = isComplete
    }
}

public struct JournalConflictInboxSnapshot: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var generation: JournalConflictScanGeneration
    public var coverage: JournalConflictInboxCoverage
    public var artifacts: [JournalConflictArtifact]
    public var issues: [JournalConflictInboxIssue]

    public init(
        generation: JournalConflictScanGeneration,
        coverage: JournalConflictInboxCoverage,
        artifacts: [JournalConflictArtifact],
        issues: [JournalConflictInboxIssue]
    ) {
        self.generation = generation
        self.coverage = coverage
        self.artifacts = artifacts
        self.issues = issues
    }

    public var description: String {
        "<conflict-inbox artifacts=\(artifacts.count) issues=\(issues.count) complete=\(coverage.isComplete)>"
    }
    public var debugDescription: String { description }
}

public struct JournalConflictRemediationSelection: Equatable, Sendable {
    public var artifactID: JournalConflictArtifactID
    public var occurrenceToken: JournalConflictOccurrenceToken
    public var scanGeneration: JournalConflictScanGeneration

    public init(
        artifactID: JournalConflictArtifactID,
        occurrenceToken: JournalConflictOccurrenceToken,
        scanGeneration: JournalConflictScanGeneration
    ) {
        self.artifactID = artifactID
        self.occurrenceToken = occurrenceToken
        self.scanGeneration = scanGeneration
    }
}

struct JournalConflictImportMaterial: Equatable, Sendable {
    var logicalDate: String
    var title: String
    var body: String
    var mediaRefs: [MediaRef]
    var creationMetadata: JournalEntryCreationMetadata
}

struct JournalConflictArchiveMaterial: Equatable, Sendable {
    var markdownRelativePath: String
    var sidecarRelativePath: String
    var markdown: Data
    var sidecar: Data
    var importedContent: JournalConflictImportMaterial
}

struct JournalConflictDiagnosticArchiveComponent: Equatable, Sendable {
    var sourceRelativePath: String
    var sourceData: Data
}

struct JournalConflictDiagnosticArchiveMaterial: Equatable, Sendable {
    var artifactID: JournalConflictArtifactID
    var occurrenceToken: JournalConflictOccurrenceToken
    var state: JournalConflictArtifactState
    var components: [JournalConflictDiagnosticArchiveComponent]
}

public enum JournalConflictInboxScannerError: Error, LocalizedError, Equatable, Sendable {
    case rootUnavailable
    case permissionDenied
    case unsafeRoot
    case rootChanged

    public var errorDescription: String? {
        switch self {
        case .rootUnavailable: return "The journal root is unavailable."
        case .permissionDenied: return "Access to the journal root was denied."
        case .unsafeRoot: return "The journal root is not safe to inspect."
        case .rootChanged: return "The journal root changed during inspection."
        }
    }
}

/// Read-only scanner for legacy numbered/iCloud-conflicted copies. It never
/// creates a namespace, requests a File Provider download, or mutates an item.
public final class JournalConflictInboxScanner: @unchecked Sendable {
    public static let defaultMaximumComponentBytes = 8 * 1024 * 1024

    private struct StableIdentity: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int64
        var modifiedNanoseconds: Int64
    }

    private struct ComponentRead: Sendable {
        var data: Data
        var identity: StableIdentity
        var digest: String
    }

    private struct LocatorRecord: Equatable, Sendable {
        var artifactID: JournalConflictArtifactID
        var collection: JournalConflictCollection
        var source: JournalConflictArtifactSource
        var stem: String
        var state: JournalConflictArtifactState
        var markdownIdentity: StableIdentity?
        var sidecarIdentity: StableIdentity?
        var markdownDigest: String?
        var sidecarDigest: String?
    }

    private struct Candidate: Sendable {
        var collection: JournalConflictCollection
        var source: JournalConflictArtifactSource
        var logicalDate: String
        var originalStorageBasename: String
        var stem: String
        var markdownURL: URL?
        var sidecarURL: URL?
    }

    private struct Evaluated: Sendable {
        var artifactID: JournalConflictArtifactID
        var logicalDate: String
        var state: JournalConflictArtifactState
        var source: JournalConflictArtifactSource
        var occurrence: JournalConflictOccurrence
        var content: JournalConflictDiffContent?
        var contentKey: String?
        var locator: LocatorRecord
    }

    private let fileSystem: any JournalFileSystem
    private let root: URL
    private let rootSalt: String
    private let maximumComponentBytes: Int
    private let registryLock = NSLock()
    private var generation: JournalConflictScanGeneration?
    private var locatorRegistry: [JournalConflictOccurrenceToken: LocatorRecord] = [:]

    public init(
        rootURL: URL,
        maximumComponentBytes: Int = JournalConflictInboxScanner.defaultMaximumComponentBytes
    ) throws {
        guard maximumComponentBytes > 0 else {
            throw JournalConflictInboxScannerError.unsafeRoot
        }
        let standardized = rootURL.standardizedFileURL
        do {
            let fs = try POSIXJournalFileSystem(rootURL: standardized)
            guard try fs.itemType(at: standardized) == .directory else {
                throw JournalConflictInboxScannerError.unsafeRoot
            }
            self.fileSystem = fs
            self.root = standardized
            guard let rootIdentity = fs.rootIdentity else {
                throw JournalConflictInboxScannerError.unsafeRoot
            }
            self.rootSalt = Self.rootSalt(rootIdentity)
            self.maximumComponentBytes = maximumComponentBytes
        } catch {
            throw Self.publicRootError(error)
        }
    }

    init(
        testingRootURL rootURL: URL,
        fileSystem: any JournalFileSystem,
        maximumComponentBytes: Int = JournalConflictInboxScanner.defaultMaximumComponentBytes
    ) {
        let descriptorFileSystem = try? POSIXJournalFileSystem(rootURL: rootURL)
        self.root = rootURL.standardizedFileURL
        self.fileSystem = fileSystem
        self.rootSalt = descriptorFileSystem?.rootIdentity.map(Self.rootSalt)
            ?? Self.digest("isolated-test-root")
        self.maximumComponentBytes = maximumComponentBytes
    }

    public func scan() throws -> JournalConflictInboxSnapshot {
        var candidates: [Candidate] = []
        var issues: [JournalConflictInboxIssue] = []
        var scanned: [JournalConflictCollection] = []

        for collection in JournalConflictCollection.allCases {
            do {
                try scanCollection(collection, candidates: &candidates, issues: &issues)
                scanned.append(collection)
            } catch {
                issues.append(.init(collection: collection, kind: .unsafeNamespace))
                issues.append(.init(collection: collection, kind: .partialCoverage))
            }
        }

        let evaluated = candidates.map(evaluate)
        let artifacts = aggregate(evaluated)
        let isComplete = scanned.count == JournalConflictCollection.allCases.count
            && !issues.contains(where: { $0.kind == .partialCoverage })
        let coverage = JournalConflictInboxCoverage(
            scannedCollections: scanned.sorted(by: { $0.rawValue < $1.rawValue }),
            isComplete: isComplete
        )
        let generationMaterial = artifacts.map {
            "\($0.id.rawValue):\($0.occurrences.map(\.token.rawValue).joined(separator: ","))"
        }.joined(separator: "|") + "#" + issues.map {
            "\($0.collection.rawValue):\($0.kind.rawValue)"
        }.joined(separator: "|") + "#\(coverage.isComplete)"
        let scanGeneration = JournalConflictScanGeneration(
            rawValue: Self.digest(rootSalt + "\0" + generationMaterial)
        )
        let registry = Dictionary(
            uniqueKeysWithValues: evaluated.map { ($0.occurrence.token, $0.locator) }
        )
        registryLock.withLock {
            generation = scanGeneration
            locatorRegistry = registry
        }
        return JournalConflictInboxSnapshot(
            generation: scanGeneration,
            coverage: coverage,
            artifacts: artifacts,
            issues: issues.sorted {
                if $0.collection != $1.collection {
                    return $0.collection.rawValue < $1.collection.rawValue
                }
                return $0.kind.rawValue < $1.kind.rawValue
            }
        )
    }

    /// Internal CAS resolver for a future remediator. UI supplies only opaque
    /// identity; root-relative locations never leave Core. A stale generation
    /// or token fails closed and requires a fresh scan.
    func resolveForRemediation(
        _ selection: JournalConflictRemediationSelection
    ) -> (collection: JournalConflictCollection, stem: String)? {
        let expected: LocatorRecord? = registryLock.withLock {
            guard generation == selection.scanGeneration,
                  let record = locatorRegistry[selection.occurrenceToken],
                  record.artifactID == selection.artifactID else { return nil }
            return record
        }
        guard let expected,
              let refreshed = try? scan(),
              refreshed.generation == selection.scanGeneration else { return nil }
        return registryLock.withLock {
            guard generation == selection.scanGeneration,
                  let current = locatorRegistry[selection.occurrenceToken],
                  current == expected else { return nil }
            return (current.collection, current.stem)
        }
    }

    /// Re-reads the exact selected pair after the generation/occurrence CAS.
    /// The returned value contains no source path and the source remains
    /// untouched. A final artifact digest comparison closes the race between
    /// locator resolution and this bounded read.
    func importMaterial(
        for selection: JournalConflictRemediationSelection
    ) -> JournalConflictImportMaterial? {
        guard let resolved = resolveForRemediation(selection),
              let parsed = Self.parseConflictStem(resolved.stem) else { return nil }
        let date = parsed.logicalDate
        let components = date.split(separator: "-")
        guard components.count == 3 else { return nil }
        let base = root.appendingPathComponent(
            resolved.collection.rawValue,
            isDirectory: true
        ).appendingPathComponent(String(components[0]), isDirectory: true)
            .appendingPathComponent(String(components[1]), isDirectory: true)
            .appendingPathComponent(resolved.stem)
        do {
            let markdown = try stableRead(base.appendingPathExtension("md"))
            let sidecarRead = try stableRead(base.appendingPathExtension("json"))
            let artifactID = JournalConflictArtifactID(
                rawValue: Self.digest(
                    rootSalt + "\0ready\0"
                        + Self.digest(markdown.digest + "\0" + sidecarRead.digest)
                )
            )
            guard artifactID == selection.artifactID else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let sidecar = try decoder.decode(JournalSidecar.self, from: sidecarRead.data)
            guard sidecar.date == date,
                  sidecar.entryID.precomposedStringWithCanonicalMapping
                    == parsed.originalStorageBasename.precomposedStringWithCanonicalMapping else {
                return nil
            }
            let decoded = try JournalMarkdownCodec.decode(
                markdown.data,
                expectedEntryID: sidecar.logicalEntryID,
                expectedRevision: sidecar.revision,
                expectedBodyDigest: sidecar.markdownBodyDigest
            )
            let presentation = Self.presentationBody(
                decoded.body,
                fallbackTitle: sidecar.title
            )
            let allMedia = Self.uniqueMedia(
                sidecar.mediaRefs + sidecar.pinnedMedia + sidecar.hiddenMedia
            )
            let pinned = Self.uniqueMedia(sidecar.pinnedMedia)
            let pinnedKeys = Set(pinned.map(\.stableKey))
            let hidden = Self.uniqueMedia(sidecar.hiddenMedia).filter {
                !pinnedKeys.contains($0.stableKey)
            }
            return JournalConflictImportMaterial(
                logicalDate: date,
                title: sidecar.title.isEmpty
                    ? (presentation.heading ?? "") : sidecar.title,
                body: presentation.body,
                mediaRefs: allMedia,
                creationMetadata: JournalEntryCreationMetadata(
                    isStarred: sidecar.isStarred,
                    pinnedMedia: pinned,
                    hiddenMedia: hidden
                )
            )
        } catch {
            return nil
        }
    }

    /// Produces exact source bytes and root-relative paths only after the same
    /// generation, occurrence, and artifact digest CAS used by import. The
    /// paths remain module-internal and never cross the controller boundary.
    func archiveMaterial(
        for selection: JournalConflictRemediationSelection
    ) -> JournalConflictArchiveMaterial? {
        guard let importedContent = importMaterial(for: selection),
              let resolved = resolveForRemediation(selection),
              let parsed = Self.parseConflictStem(resolved.stem) else { return nil }
        let components = parsed.logicalDate.split(separator: "-")
        guard components.count == 3 else { return nil }
        let relativeBase = [
            resolved.collection.rawValue,
            String(components[0]),
            String(components[1]),
            resolved.stem,
        ].joined(separator: "/")
        let base = root.appendingPathComponent(relativeBase)
        do {
            let markdown = try stableRead(base.appendingPathExtension("md"))
            let sidecar = try stableRead(base.appendingPathExtension("json"))
            let artifactID = JournalConflictArtifactID(
                rawValue: Self.digest(
                    rootSalt + "\0ready\0"
                        + Self.digest(markdown.digest + "\0" + sidecar.digest)
                )
            )
            guard artifactID == selection.artifactID else { return nil }
            return JournalConflictArchiveMaterial(
                markdownRelativePath: relativeBase + ".md",
                sidecarRelativePath: relativeBase + ".json",
                markdown: markdown.data,
                sidecar: sidecar.data,
                importedContent: importedContent
            )
        } catch {
            return nil
        }
    }

    /// Returns exact bytes only for conflict copies which cannot be imported
    /// semantically but can still be preserved losslessly. Permission,
    /// residency, size, race, and unsafe-item failures remain non-remediable.
    /// The generation, occurrence, descriptor identities, and byte digests are
    /// all revalidated before any archive transaction is constructed.
    func diagnosticArchiveMaterial(
        for selection: JournalConflictRemediationSelection
    ) -> JournalConflictDiagnosticArchiveMaterial? {
        guard let resolved = resolveForRemediation(selection),
              let parsed = Self.parseConflictStem(resolved.stem) else {
            return nil
        }
        let expected: LocatorRecord? = registryLock.withLock {
            guard generation == selection.scanGeneration,
                  let current = locatorRegistry[selection.occurrenceToken],
                  current.artifactID == selection.artifactID else { return nil }
            return current
        }
        guard let expected else { return nil }
        switch expected.state {
        case .incompletePair, .pairMismatch, .malformed:
            break
        default:
            return nil
        }

        let dateComponents = parsed.logicalDate.split(separator: "-")
        guard dateComponents.count == 3 else { return nil }
        let relativeBase = [
            expected.collection.rawValue,
            String(dateComponents[0]),
            String(dateComponents[1]),
            expected.stem,
        ].joined(separator: "/")
        let base = root.appendingPathComponent(relativeBase)
        var components: [JournalConflictDiagnosticArchiveComponent] = []

        do {
            for (pathExtension, expectedIdentity, expectedDigest) in [
                ("md", expected.markdownIdentity, expected.markdownDigest),
                ("json", expected.sidecarIdentity, expected.sidecarDigest),
            ] {
                let url = base.appendingPathExtension(pathExtension)
                guard let expectedIdentity, let expectedDigest else {
                    guard try fileSystem.itemType(at: url) == .missing else {
                        return nil
                    }
                    continue
                }
                let read = try stableRead(url)
                guard read.identity == expectedIdentity,
                      read.digest == expectedDigest else { return nil }
                components.append(
                    JournalConflictDiagnosticArchiveComponent(
                        sourceRelativePath: relativeBase + "." + pathExtension,
                        sourceData: read.data
                    )
                )
            }
        } catch {
            return nil
        }
        guard !components.isEmpty else { return nil }
        return JournalConflictDiagnosticArchiveMaterial(
            artifactID: expected.artifactID,
            occurrenceToken: selection.occurrenceToken,
            state: expected.state,
            components: components
        )
    }

    private func scanCollection(
        _ collection: JournalConflictCollection,
        candidates: inout [Candidate],
        issues: inout [JournalConflictInboxIssue]
    ) throws {
        let collectionURL = root.appendingPathComponent(collection.rawValue, isDirectory: true)
        switch try fileSystem.itemType(at: collectionURL) {
        case .missing: return
        case .directory: break
        default:
            issues.append(.init(collection: collection, kind: .unsafeNamespace))
            return
        }
        for yearURL in try safeChildren(of: collectionURL) {
            let year = yearURL.lastPathComponent
            guard year.count == 4, Int(year) != nil else {
                issues.append(.init(collection: collection, kind: .malformedNamespace))
                continue
            }
            guard try fileSystem.itemType(at: yearURL) == .directory else {
                issues.append(.init(collection: collection, kind: .unsafeNamespace))
                continue
            }
            for monthURL in try safeChildren(of: yearURL) {
                let month = monthURL.lastPathComponent
                guard month.count == 2, let monthNumber = Int(month), (1...12).contains(monthNumber) else {
                    issues.append(.init(collection: collection, kind: .malformedNamespace))
                    continue
                }
                guard try fileSystem.itemType(at: monthURL) == .directory else {
                    issues.append(.init(collection: collection, kind: .unsafeNamespace))
                    continue
                }
                try collectCandidates(
                    in: monthURL,
                    collection: collection,
                    candidates: &candidates,
                    issues: &issues
                )
            }
        }
    }

    private func collectCandidates(
        in monthURL: URL,
        collection: JournalConflictCollection,
        candidates: inout [Candidate],
        issues: inout [JournalConflictInboxIssue]
    ) throws {
        let caseSensitive = fileSystem.volumeSupportsCaseSensitiveNames(at: monthURL) ?? true
        var groups: [String: (stem: String, source: JournalConflictArtifactSource,
                             date: String, original: String, markdown: URL?, sidecar: URL?)] = [:]
        for child in try safeChildren(of: monthURL) {
            let ext = child.pathExtension
            guard ext == "md" || ext == "json" else { continue }
            let stem = child.deletingPathExtension().lastPathComponent
                .precomposedStringWithCanonicalMapping
            guard let parsed = Self.parseConflictStem(stem) else { continue }
            let keyStem = Self.pairingStem(stem, caseSensitive: caseSensitive)
            let key = keyStem + "\0" + parsed.source.rawValue
            var group = groups[key] ?? (
                stem, parsed.source, parsed.logicalDate,
                parsed.originalStorageBasename, nil, nil
            )
            if ext == "md" { group.markdown = child } else { group.sidecar = child }
            groups[key] = group
        }
        for value in groups.values {
            candidates.append(
                Candidate(
                    collection: collection,
                    source: value.source,
                    logicalDate: value.date,
                    originalStorageBasename: value.original,
                    stem: value.stem,
                    markdownURL: value.markdown,
                    sidecarURL: value.sidecar
                )
            )
        }
        _ = issues
    }

    private func safeChildren(of directory: URL) throws -> [URL] {
        let prefix = directory.standardizedFileURL.path + "/"
        let values = try fileSystem.contentsOfDirectory(at: directory)
        guard values.allSatisfy({ child in
            let path = child.standardizedFileURL.path
            return path.hasPrefix(prefix)
                && !child.lastPathComponent.isEmpty
                && child.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL
        }) else {
            throw JournalConflictInboxScannerError.unsafeRoot
        }
        return values.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
    }

    private func evaluate(_ candidate: Candidate) -> Evaluated {
        let token = JournalConflictOccurrenceToken(rawValue: Self.digest(
            rootSalt + "\0" + candidate.collection.rawValue + "\0"
                + candidate.source.rawValue + "\0" + candidate.stem
        ))
        var locator = LocatorRecord(
            artifactID: .init(rawValue: ""),
            collection: candidate.collection,
            source: candidate.source,
            stem: candidate.stem,
            state: .temporarilyUnavailable,
            markdownIdentity: nil,
            sidecarIdentity: nil,
            markdownDigest: nil,
            sidecarDigest: nil
        )
        guard let markdownURL = candidate.markdownURL,
              let sidecarURL = candidate.sidecarURL else {
            do {
                if let markdownURL = candidate.markdownURL {
                    guard try fileSystem.itemType(at: markdownURL) == .regularFile
                    else {
                        return blocked(
                            candidate,
                            token: token,
                            state: .unsafeItem,
                            locator: locator
                        )
                    }
                    guard try isResidentWithoutMaterializing(markdownURL) else {
                        return blocked(
                            candidate,
                            token: token,
                            state: .notDownloaded,
                            locator: locator
                        )
                    }
                    let markdown = try stableRead(markdownURL)
                    locator.markdownIdentity = markdown.identity
                    locator.markdownDigest = markdown.digest
                }
                if let sidecarURL = candidate.sidecarURL {
                    guard try fileSystem.itemType(at: sidecarURL) == .regularFile
                    else {
                        return blocked(
                            candidate,
                            token: token,
                            state: .unsafeItem,
                            locator: locator
                        )
                    }
                    guard try isResidentWithoutMaterializing(sidecarURL) else {
                        return blocked(
                            candidate,
                            token: token,
                            state: .notDownloaded,
                            locator: locator
                        )
                    }
                    let sidecar = try stableRead(sidecarURL)
                    locator.sidecarIdentity = sidecar.identity
                    locator.sidecarDigest = sidecar.digest
                }
                return blocked(
                    candidate,
                    token: token,
                    state: .incompletePair,
                    locator: locator
                )
            } catch let error as JournalFileSystemError {
                return blocked(
                    candidate,
                    token: token,
                    state: Self.state(for: error),
                    locator: locator
                )
            } catch {
                return blocked(
                    candidate,
                    token: token,
                    state: .temporarilyUnavailable,
                    locator: locator
                )
            }
        }
        guard (try? fileSystem.itemType(at: markdownURL)) == .regularFile,
              (try? fileSystem.itemType(at: sidecarURL)) == .regularFile else {
            return blocked(candidate, token: token, state: .unsafeItem, locator: locator)
        }
        do {
            guard try isResidentWithoutMaterializing(markdownURL),
                  try isResidentWithoutMaterializing(sidecarURL) else {
                return blocked(candidate, token: token, state: .notDownloaded, locator: locator)
            }
            let markdown = try stableRead(markdownURL)
            let sidecarRead = try stableRead(sidecarURL)
            guard try Self.lstatIdentity(markdownURL) == markdown.identity,
                  try Self.lstatIdentity(sidecarURL) == sidecarRead.identity else {
                return blocked(
                    candidate,
                    token: token,
                    state: .changedDuringScan,
                    locator: locator
                )
            }
            locator.markdownIdentity = markdown.identity
            locator.sidecarIdentity = sidecarRead.identity
            locator.markdownDigest = markdown.digest
            locator.sidecarDigest = sidecarRead.digest

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let sidecar = try decoder.decode(JournalSidecar.self, from: sidecarRead.data)
            guard sidecar.date == candidate.logicalDate,
                  sidecar.entryID.precomposedStringWithCanonicalMapping
                    == candidate.originalStorageBasename.precomposedStringWithCanonicalMapping
            else {
                return blocked(candidate, token: token, state: .pairMismatch, locator: locator)
            }
            let decoded = try JournalMarkdownCodec.decode(
                markdown.data,
                expectedEntryID: sidecar.logicalEntryID,
                expectedRevision: sidecar.revision,
                expectedBodyDigest: sidecar.markdownBodyDigest
            )
            if let logical = sidecar.logicalEntryID,
               decoded.markerEntryID != nil,
               decoded.markerEntryID != logical {
                return blocked(candidate, token: token, state: .pairMismatch, locator: locator)
            }
            let presentation = Self.presentationBody(decoded.body, fallbackTitle: sidecar.title)
            guard presentation.heading == nil || sidecar.title.isEmpty
                    || presentation.heading == sidecar.title else {
                return blocked(candidate, token: token, state: .pairMismatch, locator: locator)
            }
            let mediaCount = Set(
                (sidecar.mediaRefs + sidecar.pinnedMedia).map(\.stableKey)
            ).count
            let content = JournalConflictDiffContent(
                title: sidecar.title.isEmpty ? (presentation.heading ?? "") : sidecar.title,
                body: presentation.body,
                metadata: JournalConflictMetadataSummary(
                    logicalDate: sidecar.date,
                    isStarred: sidecar.isStarred,
                    isTrashed: sidecar.isTrashed,
                    mediaReferenceCount: mediaCount
                )
            )
            let contentKey = Self.digest(
                markdown.digest + "\0" + sidecarRead.digest
            )
            let artifactID = JournalConflictArtifactID(
                rawValue: Self.digest(rootSalt + "\0ready\0" + contentKey)
            )
            locator.artifactID = artifactID
            locator.state = .ready
            return Evaluated(
                artifactID: artifactID,
                logicalDate: candidate.logicalDate,
                state: .ready,
                source: candidate.source,
                occurrence: .init(
                    token: token,
                    collection: candidate.collection,
                    source: candidate.source,
                    state: .ready
                ),
                content: content,
                contentKey: contentKey,
                locator: locator
            )
        } catch let error as JournalFileSystemError {
            let state = Self.state(for: error)
            return blocked(candidate, token: token, state: state, locator: locator)
        } catch {
            return blocked(candidate, token: token, state: .malformed, locator: locator)
        }
    }

    private func blocked(
        _ candidate: Candidate,
        token: JournalConflictOccurrenceToken,
        state: JournalConflictArtifactState,
        locator original: LocatorRecord
    ) -> Evaluated {
        let artifactID = JournalConflictArtifactID(rawValue: Self.digest(
            rootSalt + "\0blocked\0" + candidate.collection.rawValue + "\0"
                + candidate.source.rawValue + "\0" + candidate.stem + "\0"
                + state.rawValue + "\0"
                + (original.markdownDigest ?? "missing") + "\0"
                + (original.sidecarDigest ?? "missing")
        ))
        var locator = original
        locator.artifactID = artifactID
        locator.state = state
        return Evaluated(
            artifactID: artifactID,
            logicalDate: candidate.logicalDate,
            state: state,
            source: candidate.source,
            occurrence: .init(
                token: token,
                collection: candidate.collection,
                source: candidate.source,
                state: state
            ),
            content: nil,
            contentKey: nil,
            locator: locator
        )
    }

    private func aggregate(_ values: [Evaluated]) -> [JournalConflictArtifact] {
        var groups: [JournalConflictArtifactID: [Evaluated]] = [:]
        for value in values { groups[value.artifactID, default: []].append(value) }
        return groups.values.map { group in
            let first = group[0]
            let occurrences = group.map(\.occurrence).sorted {
                if $0.collection != $1.collection {
                    return $0.collection.rawValue < $1.collection.rawValue
                }
                if $0.source != $1.source { return $0.source.rawValue < $1.source.rawValue }
                return $0.token.rawValue < $1.token.rawValue
            }
            return JournalConflictArtifact(
                id: first.artifactID,
                logicalDate: first.logicalDate,
                state: first.state,
                sources: Array(Set(group.map(\.source))).sorted(by: {
                    $0.rawValue < $1.rawValue
                }),
                occurrences: occurrences,
                content: first.state == .ready ? first.content : nil
            )
        }.sorted {
            if $0.logicalDate != $1.logicalDate { return $0.logicalDate < $1.logicalDate }
            return $0.id.rawValue < $1.id.rawValue
        }
    }

    private func stableRead(_ url: URL) throws -> ComponentRead {
        let before = try Self.lstatIdentity(url)
        guard before.size <= Int64(maximumComponentBytes) else {
            throw JournalFileSystemError.posix(
                operation: "bounded read", path: "<redacted>", code: EFBIG
            )
        }
        let data: Data
        if let posix = fileSystem as? POSIXJournalFileSystem {
            data = try posix.readRegularFile(at: url, maximumBytes: maximumComponentBytes)
        } else {
            data = try fileSystem.readRegularFile(at: url)
            guard data.count <= maximumComponentBytes else {
                throw JournalFileSystemError.posix(
                    operation: "bounded read", path: "<redacted>", code: EFBIG
                )
            }
        }
        let after = try Self.lstatIdentity(url)
        guard before == after, Int64(data.count) == after.size else {
            throw JournalFileSystemError.rootIdentityChanged("<redacted>")
        }
        return ComponentRead(data: data, identity: after, digest: Self.digest(data))
    }

    private func isResidentWithoutMaterializing(_ url: URL) throws -> Bool {
        var information = stat()
        let status = url.path.withCString { Darwin.lstat($0, &information) }
        guard status == 0 else {
            let code = errno
            throw JournalFileSystemError.posix(
                operation: "lstat", path: "<redacted>", code: code
            )
        }
        #if os(macOS) || os(iOS)
        if (information.st_flags & UInt32(SF_DATALESS)) != 0 { return false }
        #endif
        return true
    }

    private static func lstatIdentity(_ url: URL) throws -> StableIdentity {
        var value = stat()
        let result = url.path.withCString { Darwin.lstat($0, &value) }
        guard result == 0 else {
            throw JournalFileSystemError.posix(
                operation: "lstat", path: "<redacted>", code: errno
            )
        }
        guard (value.st_mode & S_IFMT) == S_IFREG, UInt64(value.st_nlink) == 1 else {
            throw JournalFileSystemError.unexpectedItem(
                path: "<redacted>", expected: "plain regular file", actual: .other
            )
        }
        return StableIdentity(
            device: UInt64(value.st_dev),
            inode: UInt64(value.st_ino),
            size: Int64(value.st_size),
            modifiedSeconds: Int64(value.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(value.st_mtimespec.tv_nsec)
        )
    }

    private static func parseConflictStem(
        _ stem: String
    ) -> (source: JournalConflictArtifactSource, logicalDate: String,
          originalStorageBasename: String)? {
        guard stem.count > 10 else { return nil }
        let date = String(stem.prefix(10))
        guard DateFormatting.day(from: date) != nil else { return nil }
        let lower = stem.lowercased()
        if let range = lower.range(of: "conflict") ?? lower.range(of: "conflicted") {
            var original = String(stem[..<range.lowerBound])
                .trimmingCharacters(in: CharacterSet(charactersIn: " -_("))
            if original.isEmpty { original = date }
            return (.conflictedCopy, date, original)
        }
        let numberedPatterns = [
            #"^(.*) \d+$"#,
            #"^(.*) \(\d+\)$"#,
            #"^(.*) copy(?: \d+)?$"#,
        ]
        for pattern in numberedPatterns {
            guard let expression = try? NSRegularExpression(
                pattern: pattern, options: [.caseInsensitive]
            ) else { continue }
            let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
            guard let match = expression.firstMatch(in: stem, range: range),
                  let originalRange = Range(match.range(at: 1), in: stem) else { continue }
            return (.numberedCopy, date, String(stem[originalRange]))
        }
        return nil
    }

    static func pairingStem(_ stem: String, caseSensitive: Bool) -> String {
        let normalized = stem.precomposedStringWithCanonicalMapping
        guard !caseSensitive else { return normalized }
        return normalized.folding(
            options: [.caseInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }

    private static func presentationBody(
        _ raw: String,
        fallbackTitle: String
    ) -> (heading: String?, body: String) {
        guard raw.hasPrefix("# "), let newline = raw.firstIndex(of: "\n") else {
            return (nil, raw)
        }
        let heading = String(raw[raw.index(raw.startIndex, offsetBy: 2)..<newline])
        var start = raw.index(after: newline)
        if start < raw.endIndex, raw[start] == "\n" { start = raw.index(after: start) }
        _ = fallbackTitle
        return (heading, String(raw[start...]))
    }

    private static func uniqueMedia(_ refs: [MediaRef]) -> [MediaRef] {
        var seen: Set<String> = []
        return refs.filter { seen.insert($0.stableKey).inserted }
    }

    private static func state(
        for error: JournalFileSystemError
    ) -> JournalConflictArtifactState {
        switch error {
        case let .posix(_, _, code):
            switch code {
            case EACCES, EPERM: return .permissionDenied
            case ENOENT: return .disappearedDuringScan
            case EFBIG: return .tooLarge
            case EAGAIN, EBUSY, ETIMEDOUT: return .temporarilyUnavailable
            default: return .temporarilyUnavailable
            }
        case .rootIdentityChanged: return .changedDuringScan
        case .unsafeAncestor, .unsafeLinkCount, .crossVolume, .unexpectedItem:
            return .unsafeItem
        case .invalidPath, .pathEscapesRoot, .rootUnavailable:
            return .disappearedDuringScan
        }
    }

    private static func publicRootError(_ error: Error) -> JournalConflictInboxScannerError {
        if let own = error as? JournalConflictInboxScannerError { return own }
        if let fileSystemError = error as? JournalFileSystemError {
            switch fileSystemError {
            case let .posix(_, _, code) where code == EACCES || code == EPERM:
                return .permissionDenied
            case .rootUnavailable: return .rootUnavailable
            case .rootIdentityChanged: return .rootChanged
            default: return .unsafeRoot
            }
        }
        return .unsafeRoot
    }

    private static func digest(_ string: String) -> String {
        digest(Data(string.utf8))
    }

    private static func rootSalt(_ identity: JournalFileSystemRootIdentity) -> String {
        digest(
            "LocalJournalConflictRootV1\0\(identity.volumeDevice):\(identity.inode):"
                + "\(identity.fileSystemIDHigh):\(identity.fileSystemIDLow):"
                + "\(identity.birthTimeSeconds):\(identity.birthTimeNanoseconds):"
                + "\(identity.generation)"
        )
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
