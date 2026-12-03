import CryptoKit
import Foundation

public struct JournalCanonicalDiagnosticArtifactID: Hashable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue.lowercased()
    }

    public var description: String { "<canonical-diagnostic-artifact>" }
    public var debugDescription: String { description }
}

public enum JournalCanonicalDiagnosticArtifactKind: String, Codable, Sendable {
    case missingMarkdown
    case missingSidecar
}

public enum JournalCanonicalDiagnosticArtifactState: String, Codable, Sendable {
    case ready
    case blocked
}

public struct JournalCanonicalDiagnosticArtifact: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var id: JournalCanonicalDiagnosticArtifactID
    public var kind: JournalCanonicalDiagnosticArtifactKind
    public var state: JournalCanonicalDiagnosticArtifactState
    public var recoverableByteCount: Int

    public init(
        id: JournalCanonicalDiagnosticArtifactID,
        kind: JournalCanonicalDiagnosticArtifactKind,
        state: JournalCanonicalDiagnosticArtifactState,
        recoverableByteCount: Int
    ) {
        self.id = id
        self.kind = kind
        self.state = state
        self.recoverableByteCount = recoverableByteCount
    }

    public var description: String {
        "<canonical-diagnostic-artifact kind=\(kind.rawValue) state=\(state.rawValue)>"
    }
    public var debugDescription: String { description }
}

public struct JournalCanonicalDiagnosticInboxSnapshot: Equatable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible
{
    public var scanGeneration: JournalProductionScanGeneration?
    public var artifacts: [JournalCanonicalDiagnosticArtifact]
    public var coverageComplete: Bool

    public init(
        scanGeneration: JournalProductionScanGeneration?,
        artifacts: [JournalCanonicalDiagnosticArtifact],
        coverageComplete: Bool
    ) {
        self.scanGeneration = scanGeneration
        self.artifacts = artifacts
        self.coverageComplete = coverageComplete
    }

    public var description: String {
        "<canonical-diagnostic-inbox artifacts=\(artifacts.count) complete=\(coverageComplete)>"
    }
    public var debugDescription: String { description }
}

public struct JournalCanonicalDiagnosticRemediationSelection: Equatable, Sendable {
    public var artifactID: JournalCanonicalDiagnosticArtifactID
    public var scanGeneration: JournalProductionScanGeneration

    public init(
        artifactID: JournalCanonicalDiagnosticArtifactID,
        scanGeneration: JournalProductionScanGeneration
    ) {
        self.artifactID = artifactID
        self.scanGeneration = scanGeneration
    }
}

public enum JournalCanonicalDiagnosticRemediationOutcome: Equatable, Sendable {
    case archived(count: Int)
    case alreadyArchived
    case staleSelection
    case outcomePending
    case blocked(JournalProductionAccessBlocker)
}

enum JournalCanonicalDiagnosticScannerError: Error, Equatable, Sendable {
    case unavailable
    case unsafe
}

private struct JournalCanonicalDiagnosticPair: Sendable {
    var locator: StorageLocator
    var markdownURL: URL?
    var sidecarURL: URL?
}

struct JournalCanonicalDiagnosticArchiveMaterial: Equatable, Sendable {
    var artifact: JournalCanonicalDiagnosticArtifact
    var sourceRelativePath: String
    var sourceData: Data
}

struct JournalCanonicalDiagnosticScanResult: Sendable {
    var artifacts: [JournalCanonicalDiagnosticArtifact]
    var materials: [JournalCanonicalDiagnosticArtifactID: JournalCanonicalDiagnosticArchiveMaterial]
    var coverageComplete: Bool
}

struct JournalCanonicalDiagnosticScanner: Sendable {
    static let defaultMaximumComponentBytes = 8 * 1024 * 1024

    let rootURL: URL
    let fileSystem: POSIXJournalFileSystem
    let maximumComponentBytes: Int

    init(
        rootURL: URL,
        fileSystem: POSIXJournalFileSystem? = nil,
        maximumComponentBytes: Int = defaultMaximumComponentBytes
    ) throws {
        guard maximumComponentBytes > 0 else {
            throw JournalCanonicalDiagnosticScannerError.unsafe
        }
        let root = rootURL.standardizedFileURL
        self.rootURL = root
        self.fileSystem = try fileSystem ?? POSIXJournalFileSystem(rootURL: root)
        self.maximumComponentBytes = maximumComponentBytes
    }

    func scan() throws -> JournalCanonicalDiagnosticScanResult {
        guard try fileSystem.itemType(at: rootURL) == .directory else {
            throw JournalCanonicalDiagnosticScannerError.unavailable
        }
        let entriesRoot = rootURL.appendingPathComponent("entries", isDirectory: true)
        switch try fileSystem.itemType(at: entriesRoot) {
        case .missing:
            return JournalCanonicalDiagnosticScanResult(
                artifacts: [],
                materials: [:],
                coverageComplete: true
            )
        case .directory:
            break
        default:
            throw JournalCanonicalDiagnosticScannerError.unsafe
        }

        var pairs: [StorageLocator: JournalCanonicalDiagnosticPair] = [:]
        var coverageComplete = true
        for yearURL in try fileSystem.contentsOfDirectory(at: entriesRoot) {
            let year = yearURL.lastPathComponent
            guard isCanonicalYear(year),
                  try fileSystem.itemType(at: yearURL) == .directory else {
                if !year.hasPrefix(".") { coverageComplete = false }
                continue
            }
            for monthURL in try fileSystem.contentsOfDirectory(at: yearURL) {
                let month = monthURL.lastPathComponent
                guard isCanonicalMonth(month),
                      try fileSystem.itemType(at: monthURL) == .directory else {
                    if !month.hasPrefix(".") { coverageComplete = false }
                    continue
                }
                for fileURL in try fileSystem.contentsOfDirectory(at: monthURL) {
                    let ext = fileURL.pathExtension.lowercased()
                    guard ext == "md" || ext == "json" else { continue }
                    guard !isConflictOrDuplicateCopy(fileURL) else { continue }
                    let basename = fileURL.deletingPathExtension().lastPathComponent
                    guard let locator = try? StorageLocator(
                        legacyStorageBasename: basename
                    ), locator.dateString.hasPrefix("\(year)-\(month)-") else {
                        if !fileURL.lastPathComponent.hasPrefix(".") {
                            coverageComplete = false
                        }
                        continue
                    }
                    var pair = pairs[locator] ?? JournalCanonicalDiagnosticPair(
                        locator: locator,
                        markdownURL: nil,
                        sidecarURL: nil
                    )
                    if ext == "md" { pair.markdownURL = fileURL }
                    else { pair.sidecarURL = fileURL }
                    pairs[locator] = pair
                }
            }
        }

        var artifacts: [JournalCanonicalDiagnosticArtifact] = []
        var materials: [
            JournalCanonicalDiagnosticArtifactID: JournalCanonicalDiagnosticArchiveMaterial
        ] = [:]
        for pair in pairs.values.sorted(by: {
            $0.locator.storageBasename < $1.locator.storageBasename
        }) {
            let kind: JournalCanonicalDiagnosticArtifactKind
            let sourceURL: URL
            if pair.markdownURL == nil, let sidecarURL = pair.sidecarURL {
                kind = .missingMarkdown
                sourceURL = sidecarURL
            } else if pair.sidecarURL == nil, let markdownURL = pair.markdownURL {
                kind = .missingSidecar
                sourceURL = markdownURL
            } else {
                continue
            }

            let relativePath = try relativePath(for: sourceURL)
            let sourceData: Data
            do {
                sourceData = try fileSystem.readRegularFile(
                    at: sourceURL,
                    maximumBytes: maximumComponentBytes
                )
            } catch {
                let artifact = artifact(
                    kind: kind,
                    relativePath: relativePath,
                    sourceData: Data(),
                    state: .blocked
                )
                artifacts.append(artifact)
                coverageComplete = false
                continue
            }
            let ready = componentIsRecoverable(
                kind: kind,
                data: sourceData,
                locator: pair.locator
            )
            let artifact = artifact(
                kind: kind,
                relativePath: relativePath,
                sourceData: sourceData,
                state: ready ? .ready : .blocked
            )
            artifacts.append(artifact)
            guard ready else {
                coverageComplete = false
                continue
            }
            materials[artifact.id] = JournalCanonicalDiagnosticArchiveMaterial(
                artifact: artifact,
                sourceRelativePath: relativePath,
                sourceData: sourceData
            )
        }

        artifacts.sort { $0.id.rawValue < $1.id.rawValue }
        return JournalCanonicalDiagnosticScanResult(
            artifacts: artifacts,
            materials: materials,
            coverageComplete: coverageComplete
        )
    }

    private func componentIsRecoverable(
        kind: JournalCanonicalDiagnosticArtifactKind,
        data: Data,
        locator: StorageLocator
    ) -> Bool {
        // A deletion pulse is the trace of an entry being deleted, not an
        // orphaned half worth preserving.
        guard !JournalDeletionPulse.isPulse(data) else { return false }
        switch kind {
        case .missingMarkdown:
            guard case .success(let sidecar) = JournalDiagnosticDecoder.sidecar(
                data,
                entryID: try? EntryID.deterministicLegacy(
                    storageBasename: locator.storageBasename
                )
            ), sidecar.date == locator.dateString,
            (try? sidecar.resolvedLogicalEntryID(for: locator)) != nil else {
                return false
            }
            let storageID = sidecar.entryID.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            return storageID.isEmpty
                ? sidecar.revision.isLegacy
                : storageID == locator.storageBasename

        case .missingSidecar:
            guard case .success = JournalDiagnosticDecoder.markdown(
                data,
                entryID: try? EntryID.deterministicLegacy(
                    storageBasename: locator.storageBasename
                )
            ) else { return false }
            return true
        }
    }

    private func artifact(
        kind: JournalCanonicalDiagnosticArtifactKind,
        relativePath: String,
        sourceData: Data,
        state: JournalCanonicalDiagnosticArtifactState
    ) -> JournalCanonicalDiagnosticArtifact {
        var material = Data("LocalJournalCanonicalDiagnosticArtifactV1\0".utf8)
        material.append(contentsOf: kind.rawValue.utf8)
        material.append(0)
        material.append(contentsOf: relativePath.utf8)
        material.append(0)
        material.append(contentsOf: SHA256.hash(data: sourceData))
        let id = JournalCanonicalDiagnosticArtifactID(
            rawValue: SHA256.hash(data: material).map {
                String(format: "%02x", $0)
            }.joined()
        )
        return JournalCanonicalDiagnosticArtifact(
            id: id,
            kind: kind,
            state: state,
            recoverableByteCount: sourceData.count
        )
    }

    private func relativePath(for url: URL) throws -> String {
        let rootComponents = rootURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.count > rootComponents.count,
              Array(components.prefix(rootComponents.count)) == rootComponents else {
            throw JournalCanonicalDiagnosticScannerError.unsafe
        }
        let relative = components.dropFirst(rootComponents.count)
        guard relative.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/")
        }) else {
            throw JournalCanonicalDiagnosticScannerError.unsafe
        }
        return relative.joined(separator: "/")
    }

    private func isCanonicalYear(_ value: String) -> Bool {
        value.count == 4 && value.allSatisfy(\.isNumber)
    }

    private func isCanonicalMonth(_ value: String) -> Bool {
        guard value.count == 2, value.allSatisfy(\.isNumber),
              let month = Int(value) else { return false }
        return (1...12).contains(month)
    }

    private func isConflictOrDuplicateCopy(_ url: URL) -> Bool {
        let lowercase = url.lastPathComponent.lowercased()
        if lowercase.contains("-conflict-")
            || lowercase.contains("conflicted copy") {
            return true
        }
        let stem = url.deletingPathExtension().lastPathComponent
        guard let separator = stem.lastIndex(of: " ") else { return false }
        let suffix = stem[stem.index(after: separator)...]
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }
}

private struct JournalCanonicalDiagnosticArchiveManifest: Codable, Equatable {
    var schemaVersion: Int
    var issueKind: JournalCanonicalDiagnosticArtifactKind
    var sourceRelativePath: String
    var sourceSHA256: String
    var sourceByteCount: Int
}

enum JournalCanonicalDiagnosticArchiveError: Error, Equatable, Sendable {
    case blocked
    case outcomePending
}

enum JournalCanonicalDiagnosticArchiveOutcome: Equatable, Sendable {
    case archived(count: Int)
    case alreadyArchived
    case staleSelection
}

struct JournalCanonicalDiagnosticArchiveService: Sendable {
    let rootURL: URL
    let scanner: JournalCanonicalDiagnosticScanner
    let fileSystem: POSIXJournalFileSystem
    let transaction: JournalTransactionEngine
    let repositoryLock: JournalRepositoryLock
    let coordinator: any JournalCanonicalAccessCoordinating

    func archive(
        _ selections: [JournalCanonicalDiagnosticRemediationSelection]
    ) async throws -> JournalCanonicalDiagnosticArchiveOutcome {
        guard !selections.isEmpty,
              Set(selections.map(\.artifactID)).count == selections.count,
              Set(selections.map(\.scanGeneration)).count == 1 else {
            throw JournalCanonicalDiagnosticArchiveError.blocked
        }
        let sorted = selections.sorted {
            $0.artifactID.rawValue < $1.artifactID.rawValue
        }
        let operationID = Self.operationID(for: sorted)
        let semantic = JournalSemanticCommand.payload(
            Self.semanticPayload(for: sorted)
        )
        let plan = JournalCanonicalAccessPlan.recovery(rootURL: rootURL)
        do {
            return try await coordinator.coordinate(intents: plan.intents) { updated in
                try validateCoordinatedCanonicalAccess(
                    requested: plan.intents,
                    updated: updated,
                    rootURL: rootURL,
                    fileSystem: fileSystem
                )
                return try repositoryLock.withLock {
                    try transaction.prepareForMutation(operationID: operationID)
                    switch try transaction.reconcileOperation(
                        operationID: operationID,
                        semanticCommand: semantic
                    ) {
                    case .alreadyApplied, .recoveredAndApplied:
                        return .alreadyArchived
                    case .conflict:
                        throw JournalCanonicalDiagnosticArchiveError.blocked
                    case .discardedUncommitted, .unknown:
                        break
                    }

                    let scan = try scanner.scan()
                    let materials = try sorted.map { selection in
                        guard let material = scan.materials[selection.artifactID]
                        else { throw JournalCanonicalDiagnosticArchiveError.blocked }
                        return material
                    }
                    try prepareArchiveDirectories(for: materials)
                    var mutations: [JournalFileMutation] = []
                    for material in materials {
                        let paths = archivePaths(for: material)
                        let manifest = try manifestData(for: material)
                        guard try destinationIsMissingOrExact(
                            paths.payload,
                            expected: material.sourceData
                        ), try destinationIsMissingOrExact(
                            paths.manifest,
                            expected: manifest
                        ) else {
                            throw JournalCanonicalDiagnosticArchiveError.blocked
                        }
                        mutations.append(
                            JournalFileMutation(
                                relativePath: paths.payload,
                                newData: material.sourceData
                            )
                        )
                        mutations.append(
                            JournalFileMutation(
                                relativePath: paths.manifest,
                                newData: manifest
                            )
                        )
                        mutations.append(
                            JournalFileMutation(
                                relativePath: material.sourceRelativePath,
                                newData: nil
                            )
                        )
                    }
                    _ = try transaction.execute(
                        operationID: operationID,
                        mutations: mutations,
                        semanticCommand: semantic
                    )
                    return .archived(count: materials.count)
                }
            }
        } catch JournalTransactionError.operationOutcomePending {
            throw JournalCanonicalDiagnosticArchiveError.outcomePending
        }
    }

    private func archivePaths(
        for material: JournalCanonicalDiagnosticArchiveMaterial
    ) -> (directory: String, payload: String, manifest: String) {
        let key = material.artifact.id.rawValue
        let ext = material.artifact.kind == .missingMarkdown ? "json" : "md"
        let directory = "diagnostic-archive/v1/\(key.prefix(2))"
        return (
            directory,
            "\(directory)/\(key).\(ext)",
            "\(directory)/\(key).manifest.json"
        )
    }

    private func prepareArchiveDirectories(
        for materials: [JournalCanonicalDiagnosticArchiveMaterial]
    ) throws {
        for directory in Set(materials.map { archivePaths(for: $0).directory }) {
            var current = rootURL
            for component in directory.split(separator: "/").map(String.init) {
                current.appendPathComponent(component, isDirectory: true)
                switch try fileSystem.itemType(at: current) {
                case .missing:
                    try fileSystem.createDirectory(at: current)
                    try fileSystem.synchronizeDirectory(
                        at: current.deletingLastPathComponent()
                    )
                case .directory:
                    break
                default:
                    throw JournalCanonicalDiagnosticArchiveError.blocked
                }
            }
        }
    }

    private func manifestData(
        for material: JournalCanonicalDiagnosticArchiveMaterial
    ) throws -> Data {
        let manifest = JournalCanonicalDiagnosticArchiveManifest(
            schemaVersion: 1,
            issueKind: material.artifact.kind,
            sourceRelativePath: material.sourceRelativePath,
            sourceSHA256: SHA256.hash(data: material.sourceData).map {
                String(format: "%02x", $0)
            }.joined(),
            sourceByteCount: material.sourceData.count
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(manifest)
    }

    private func destinationIsMissingOrExact(
        _ relativePath: String,
        expected: Data
    ) throws -> Bool {
        let url = rootURL.appendingPathComponent(relativePath)
        switch try fileSystem.itemType(at: url) {
        case .missing:
            return true
        case .regularFile:
            return try fileSystem.readRegularFile(
                at: url,
                maximumBytes: JournalCanonicalDiagnosticScanner
                    .defaultMaximumComponentBytes
            ) == expected
        default:
            return false
        }
    }

    private static func semanticPayload(
        for selections: [JournalCanonicalDiagnosticRemediationSelection]
    ) -> Data {
        var payload = Data("LocalJournalCanonicalDiagnosticArchiveCommandV1\0".utf8)
        for selection in selections {
            payload.append(contentsOf: selection.scanGeneration.rawValue.utf8)
            payload.append(0)
            payload.append(contentsOf: selection.artifactID.rawValue.utf8)
            payload.append(0)
        }
        return payload
    }

    private static func operationID(
        for selections: [JournalCanonicalDiagnosticRemediationSelection]
    ) -> UUID {
        var namespace = archiveNamespace.uuid
        var input = withUnsafeBytes(of: &namespace) { Data($0) }
        input.append(semanticPayload(for: selections))
        var bytes = Array(Insecure.SHA1.hash(data: input).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(
            uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            )
        )
    }

    private static let archiveNamespace = UUID(
        uuidString: "a0ce6dd8-014d-5d47-8733-f36fb0588bbc"
    )!
}
