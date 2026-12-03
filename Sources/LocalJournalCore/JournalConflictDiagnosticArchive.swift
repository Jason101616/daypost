import CryptoKit
import Foundation

public enum JournalConflictDiagnosticRemediationOutcome: Equatable, Sendable {
    case archived(count: Int)
    case alreadyArchived
    case staleSelection
    case outcomePending
    case blocked(JournalProductionAccessBlocker)
}

private struct JournalConflictDiagnosticArchiveManifest: Codable, Equatable {
    struct Component: Codable, Equatable {
        var sourceRelativePath: String
        var sourceSHA256: String
        var sourceByteCount: Int
    }

    var schemaVersion: Int
    var issueState: JournalConflictArtifactState
    var components: [Component]
}

enum JournalConflictDiagnosticArchiveError: Error, Equatable, Sendable {
    case blocked
    case outcomePending
}

enum JournalConflictDiagnosticArchiveOutcome: Equatable, Sendable {
    case archived(count: Int)
    case alreadyArchived
    case staleSelection
}

/// Backup-gated by `JournalProductionAccessController`, this service preserves
/// unimportable conflict components byte-for-byte with a restoration manifest.
/// It never fabricates a missing markdown/sidecar component or decodes malformed
/// content into a canonical entry. Source removal is committed in the same WAL
/// transaction as every archive payload and manifest.
struct JournalConflictDiagnosticArchiveService: Sendable {
    static let maximumSelectionCount = 512

    let rootURL: URL
    let scanner: JournalConflictInboxScanner
    let fileSystem: POSIXJournalFileSystem
    let transaction: JournalTransactionEngine
    let repositoryLock: JournalRepositoryLock
    let coordinator: any JournalCanonicalAccessCoordinating

    func archive(
        _ selections: [JournalConflictRemediationSelection]
    ) async throws -> JournalConflictDiagnosticArchiveOutcome {
        guard !selections.isEmpty,
              selections.count <= Self.maximumSelectionCount,
              Set(selections.map(\.occurrenceToken)).count == selections.count,
              Set(selections.map(\.scanGeneration)).count == 1 else {
            throw JournalConflictDiagnosticArchiveError.blocked
        }
        let sorted = selections.sorted {
            $0.occurrenceToken.rawValue < $1.occurrenceToken.rawValue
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
                        throw JournalConflictDiagnosticArchiveError.blocked
                    case .discardedUncommitted, .unknown:
                        break
                    }

                    let observed = try scanner.scan()
                    guard observed.coverage.isComplete,
                          observed.issues.isEmpty,
                          observed.generation == sorted[0].scanGeneration else {
                        return .staleSelection
                    }
                    let materials = try sorted.map { selection in
                        guard let material = scanner.diagnosticArchiveMaterial(
                            for: selection
                        ) else {
                            throw JournalConflictDiagnosticArchiveError.blocked
                        }
                        return material
                    }
                    try prepareArchiveDirectories(for: materials)

                    var mutations: [JournalFileMutation] = []
                    for material in materials {
                        let paths = archivePaths(for: material)
                        let manifest = try manifestData(for: material)
                        guard paths.payloads.count == material.components.count,
                              try destinationIsMissingOrExact(
                                paths.manifest,
                                expected: manifest
                              ) else {
                            throw JournalConflictDiagnosticArchiveError.blocked
                        }
                        for (component, payloadPath) in zip(
                            material.components,
                            paths.payloads
                        ) {
                            guard try destinationIsMissingOrExact(
                                payloadPath,
                                expected: component.sourceData
                            ) else {
                                throw JournalConflictDiagnosticArchiveError.blocked
                            }
                            mutations.append(
                                JournalFileMutation(
                                    relativePath: payloadPath,
                                    newData: component.sourceData
                                )
                            )
                        }
                        mutations.append(
                            JournalFileMutation(
                                relativePath: paths.manifest,
                                newData: manifest
                            )
                        )
                        mutations.append(contentsOf: material.components.map {
                            JournalFileMutation(
                                relativePath: $0.sourceRelativePath,
                                newData: nil
                            )
                        })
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
            throw JournalConflictDiagnosticArchiveError.outcomePending
        }
    }

    private func archivePaths(
        for material: JournalConflictDiagnosticArchiveMaterial
    ) -> (directory: String, payloads: [String], manifest: String) {
        let key = Self.archiveKey(for: material)
        let directory = "conflict-diagnostic-archive/v1/\(key.prefix(2))"
        let payloads = material.components.map { component in
            let ext = URL(fileURLWithPath: component.sourceRelativePath)
                .pathExtension.lowercased()
            return "\(directory)/\(key).\(ext)"
        }
        return (
            directory,
            payloads,
            "\(directory)/\(key).manifest.json"
        )
    }

    private func prepareArchiveDirectories(
        for materials: [JournalConflictDiagnosticArchiveMaterial]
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
                    throw JournalConflictDiagnosticArchiveError.blocked
                }
            }
        }
    }

    private func manifestData(
        for material: JournalConflictDiagnosticArchiveMaterial
    ) throws -> Data {
        let manifest = JournalConflictDiagnosticArchiveManifest(
            schemaVersion: 1,
            issueState: material.state,
            components: material.components.map { component in
                JournalConflictDiagnosticArchiveManifest.Component(
                    sourceRelativePath: component.sourceRelativePath,
                    sourceSHA256: SHA256.hash(data: component.sourceData).map {
                        String(format: "%02x", $0)
                    }.joined(),
                    sourceByteCount: component.sourceData.count
                )
            }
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
                maximumBytes: JournalConflictInboxScanner.defaultMaximumComponentBytes
            ) == expected
        default:
            return false
        }
    }

    private static func archiveKey(
        for material: JournalConflictDiagnosticArchiveMaterial
    ) -> String {
        digest(
            Data(
                (
                    "LocalJournalConflictDiagnosticArchiveKeyV1\0"
                        + material.artifactID.rawValue + "\0"
                        + material.occurrenceToken.rawValue
                ).utf8
            )
        )
    }

    private static func semanticPayload(
        for selections: [JournalConflictRemediationSelection]
    ) -> Data {
        var payload = Data(
            "LocalJournalConflictDiagnosticArchiveCommandV1\0".utf8
        )
        for selection in selections {
            payload.append(contentsOf: selection.scanGeneration.rawValue.utf8)
            payload.append(0)
            payload.append(contentsOf: selection.artifactID.rawValue.utf8)
            payload.append(0)
            payload.append(contentsOf: selection.occurrenceToken.rawValue.utf8)
            payload.append(0)
        }
        return payload
    }

    private static func operationID(
        for selections: [JournalConflictRemediationSelection]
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

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static let archiveNamespace = UUID(
        uuidString: "4da514c9-f521-5c05-9cbc-15e50245e23d"
    )!
}
