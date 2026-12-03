import CryptoKit
import Foundation

public enum JournalLegacyValidatedInventoryError: Error, Equatable, Sendable {
    case canonicalEventMismatch
    case invalidBranchGraph
    case incompleteOperation
    case canonicalDivergence
    case duplicatePair
    case invalidPair
    case unquarantinedPair
    case invalidQuarantine
    case unsupportedFutureSidecar(Int)
    case missingPairForVisibleHead
    case ambiguousDraftBase
    case invalidDraft
    case invalidCreatedAtEvidence
    case importerArtifactRejected
}

public struct JournalLegacyRawBranchEventEvidence: Equatable, Sendable {
    public let event: JournalEntryBranchEvent
    public let canonicalBytes: Data

    public init(event: JournalEntryBranchEvent, canonicalBytes: Data) {
        self.event = event
        self.canonicalBytes = canonicalBytes
    }
}

/// Raw materialized pair evidence. Nil is not interpreted as an empty file: it
/// is an explicit half-pair that requires matching quarantine evidence.
public struct JournalLegacyRawExactPairCandidate: Equatable, Sendable {
    public let locator: StorageLocator
    public let markdownBytes: Data?
    public let sidecarBytes: Data?

    public init(
        locator: StorageLocator,
        markdownBytes: Data?,
        sidecarBytes: Data?
    ) {
        self.locator = locator
        self.markdownBytes = markdownBytes
        self.sidecarBytes = sidecarBytes
    }

    public var evidenceDigest: String {
        var material = Data()
        JournalLegacyValidatedInventoryCodec.append(locator.dateString, to: &material)
        JournalLegacyValidatedInventoryCodec.append(
            locator.storageBasename,
            to: &material
        )
        JournalLegacyValidatedInventoryCodec.append(
            markdownBytes.map {
                JournalLegacyValidatedInventoryCodec.digest(
                    domain: "LocalJournal.LegacyInventory.Markdown.v1",
                    data: $0
                )
            } ?? "missing",
            to: &material
        )
        JournalLegacyValidatedInventoryCodec.append(
            sidecarBytes.map {
                JournalLegacyValidatedInventoryCodec.digest(
                    domain: "LocalJournal.LegacyInventory.Sidecar.v1",
                    data: $0
                )
            } ?? "missing",
            to: &material
        )
        return JournalLegacyValidatedInventoryCodec.digest(
            domain: "LocalJournal.LegacyInventory.PairEvidence.v1",
            data: material
        )
    }
}

public enum JournalLegacyQuarantineReason: String, Codable, Sendable {
    case missingMarkdownRetained
    case missingSidecarRetained
    case invalidPairRetained
}

public struct JournalLegacyRawQuarantineEvidence: Equatable, Sendable {
    public let candidateEvidenceDigest: String
    public let reason: JournalLegacyQuarantineReason

    public init(
        candidate: JournalLegacyRawExactPairCandidate,
        reason: JournalLegacyQuarantineReason
    ) {
        candidateEvidenceDigest = candidate.evidenceDigest
        self.reason = reason
    }
}

public enum JournalLegacyRawDraftEvidence: Sendable {
    case firstInstall(JournalFirstInstallDraftRecord)
    case editorRecovery(JournalDraftRecoveryRecord)
}

public enum JournalLegacyValidatedRootKind: String, Codable, Sendable {
    case visible
    case trash
    case conflict
    case tombstone
    case historyAbsentVisible
    case historyAbsentTrash
    case draftBaseAnchor
}

public struct JournalLegacyValidatedImportBinding: Codable, Equatable, Sendable {
    public let sourceKind: JournalLegacyImportSourceKind
    public let sourceDigest: String
    public let sourceEventHash: String?
    public let entryID: EntryID
    public let rootKind: JournalLegacyValidatedRootKind
    public let exactPairDigest: String?
    public let verifiedCreatedAtMilliseconds: Int64?
}

public enum JournalLegacyValidatedDraftKind: String, Codable, Sendable {
    case firstInstall
    case editorRecovery
}

public enum JournalLegacyValidatedDraftBaseDisposition: String, Codable, Sendable {
    case unbound
    case visibleRoot
    case draftBaseAnchor
    case manualRecoveryRequired
}

public struct JournalLegacyValidatedDraftDescriptor: Codable, Equatable, Sendable {
    public let draftKind: JournalLegacyValidatedDraftKind
    public let draftDigest: String
    public let generation: UInt64
    public let entryID: EntryID?
    public let baseDisposition: JournalLegacyValidatedDraftBaseDisposition
    public let baseSourceDigest: String?
}

public struct JournalLegacyValidatedQuarantineDescriptor: Codable, Equatable,
    Sendable {
    public let candidateEvidenceDigest: String
    public let reason: JournalLegacyQuarantineReason
}

/// Frozen result of validating only supplied raw evidence through existing
/// branch, sidecar, Markdown, revision, and importer validators. The builder
/// accepts no caller-provided complete/materialized flags.
public struct JournalLegacyValidatedInventory: Sendable {
    public let sourceFingerprint: String
    public let importerArtifacts: [JournalLegacyShadowImportArtifact]
    public let bindings: [JournalLegacyValidatedImportBinding]
    public let drafts: [JournalLegacyValidatedDraftDescriptor]
    public let quarantines: [JournalLegacyValidatedQuarantineDescriptor]

    public static func freeze(
        branchEvents rawEvents: [JournalLegacyRawBranchEventEvidence],
        exactPairCandidates rawPairs: [JournalLegacyRawExactPairCandidate],
        quarantineEvidence rawQuarantines: [JournalLegacyRawQuarantineEvidence],
        drafts rawDrafts: [JournalLegacyRawDraftEvidence],
        canonicalDivergences: [JournalEntryCanonicalDivergence]
    ) throws -> Self {
        guard canonicalDivergences.isEmpty else {
            throw JournalLegacyValidatedInventoryError.canonicalDivergence
        }

        var rawEventByHash: [String: JournalLegacyRawBranchEventEvidence] = [:]
        for raw in rawEvents {
            let canonical: Data
            do {
                canonical = try raw.event.canonicalJSONData()
            } catch {
                throw JournalLegacyValidatedInventoryError.invalidBranchGraph
            }
            guard canonical == raw.canonicalBytes else {
                throw JournalLegacyValidatedInventoryError.canonicalEventMismatch
            }
            if let existing = rawEventByHash[raw.event.selfHash], existing != raw {
                throw JournalLegacyValidatedInventoryError.invalidBranchGraph
            }
            rawEventByHash[raw.event.selfHash] = raw
        }

        let graph: JournalEntryBranchSnapshot
        do {
            graph = try JournalEntryBranchGraph.validate(
                events: rawEventByHash.values.map(\.event)
            )
        } catch {
            throw JournalLegacyValidatedInventoryError.invalidBranchGraph
        }
        guard graph.incompleteOperationIDs.isEmpty else {
            throw JournalLegacyValidatedInventoryError.incompleteOperation
        }

        let quarantineByDigest = Dictionary(
            grouping: rawQuarantines,
            by: \.candidateEvidenceDigest
        )
        guard quarantineByDigest.values.allSatisfy({ $0.count == 1 }) else {
            throw JournalLegacyValidatedInventoryError.invalidQuarantine
        }
        var consumedQuarantines = Set<String>()
        var validatedPairs: [ValidatedPair] = []
        var quarantines: [JournalLegacyValidatedQuarantineDescriptor] = []
        var seenCandidateDigests = Set<String>()
        for candidate in rawPairs {
            guard seenCandidateDigests.insert(candidate.evidenceDigest).inserted else {
                throw JournalLegacyValidatedInventoryError.duplicatePair
            }
            if let sidecar = candidate.sidecarBytes,
               case .unsupportedFuture(let version) =
                    JournalLegacyShadowImporter.classifySidecar(sidecar) {
                throw JournalLegacyValidatedInventoryError
                    .unsupportedFutureSidecar(version)
            }
            do {
                validatedPairs.append(try validatePair(candidate))
            } catch let error as JournalLegacyValidatedInventoryError {
                if case .unsupportedFutureSidecar = error { throw error }
                guard let evidence = quarantineByDigest[candidate.evidenceDigest]?.first,
                      quarantineReasonMatches(evidence.reason, candidate: candidate)
                else {
                    throw JournalLegacyValidatedInventoryError.unquarantinedPair
                }
                consumedQuarantines.insert(candidate.evidenceDigest)
                quarantines.append(
                    JournalLegacyValidatedQuarantineDescriptor(
                        candidateEvidenceDigest: candidate.evidenceDigest,
                        reason: evidence.reason
                    )
                )
            } catch {
                throw JournalLegacyValidatedInventoryError.invalidPair
            }
        }
        guard consumedQuarantines == Set(quarantineByDigest.keys) else {
            throw JournalLegacyValidatedInventoryError.invalidQuarantine
        }

        guard Set(validatedPairs.map(\.entry.locator)).count
                == validatedPairs.count,
              Set(validatedPairs.map(\.entry.id)).count
                == validatedPairs.count else {
            throw JournalLegacyValidatedInventoryError.duplicatePair
        }
        let pairByEntryID = Dictionary(
            uniqueKeysWithValues: validatedPairs.map { ($0.entry.id, $0) }
        )
        let headsByEntryID = Dictionary(grouping: graph.heads, by: \.entryID)
        for (entryID, heads) in headsByEntryID {
            let snapshotHeads = heads.filter {
                if case .snapshot = $0.event.payload { return true }
                return false
            }
            if snapshotHeads.isEmpty {
                if pairByEntryID[entryID] != nil {
                    throw JournalLegacyValidatedInventoryError.canonicalDivergence
                }
                continue
            }
            guard let pair = pairByEntryID[entryID] else {
                throw JournalLegacyValidatedInventoryError
                    .missingPairForVisibleHead
            }
            guard try snapshotHeads.contains(where: {
                try pairMatchesHead(pair, head: $0)
            }) else {
                throw JournalLegacyValidatedInventoryError.canonicalDivergence
            }
        }

        let allGraphEntryIDs = Set(graph.events.map(\.entryID))
        var artifacts: [JournalLegacyShadowImportArtifact] = []
        var bindings: [JournalLegacyValidatedImportBinding] = []
        let verifiedCreationDates = graph.verifiedCreationDates()
        for head in graph.heads {
            guard let raw = rawEventByHash[head.eventHash] else {
                throw JournalLegacyValidatedInventoryError.invalidBranchGraph
            }
            let isConflict = (headsByEntryID[head.entryID]?.count ?? 0) > 1
            let pair = pairByEntryID[head.entryID]
            let role: JournalLegacyValidatedRootKind
            let pairState: JournalLegacyImportPairState
            let sidecar: Data?
            switch head.event.payload {
            case .snapshot(let content):
                role = isConflict
                    ? .conflict
                    : ((try decodedSidecar(content.canonicalSidecarJSON)).isTrashed
                        ? .trash : .visible)
                pairState = .complete
                sidecar = content.canonicalSidecarJSON
            case .tombstone:
                role = .tombstone
                pairState = .notApplicable
                sidecar = nil
            }
            let sourceKind: JournalLegacyImportSourceKind = isConflict
                ? .conflictHead : .branchHead
            let binding = JournalLegacyValidatedImportBinding(
                sourceKind: sourceKind,
                sourceDigest: sourceDigest(raw.canonicalBytes),
                sourceEventHash: head.eventHash,
                entryID: head.entryID,
                rootKind: role,
                exactPairDigest: pair.flatMap { candidate in
                    (try? pairMatchesHead(candidate, head: head)) == true
                        ? candidate.pairDigest : nil
                },
                verifiedCreatedAtMilliseconds: try verifiedCreationDates[
                    head.entryID
                ].map(milliseconds)
            )
            let artifact = JournalLegacyShadowImportArtifact(
                sourceKind: sourceKind,
                event: head.event,
                canonicalLegacyEventBytes: raw.canonicalBytes,
                canonicalSidecarBytes: sidecar,
                migrationRole: .visibleRoot,
                pairState: pairState,
                operationState: .complete,
                materializationState: .materialized,
                validatedInventoryBinding: binding
            )
            artifacts.append(artifact)
            bindings.append(binding)
        }

        var historyAbsentPairSources: [Revision: BaseSource] = [:]
        for pair in validatedPairs where !allGraphEntryIDs.contains(pair.entry.id) {
            let event: JournalEntryBranchEvent
            do {
                event = try JournalEntryBranchEvent.deterministicBaseline(
                    for: pair.entry,
                    canonicalSidecarJSON: pair.sidecarBytes
                )
            } catch {
                throw JournalLegacyValidatedInventoryError.invalidPair
            }
            let canonical = try event.canonicalJSONData()
            let kind: JournalLegacyValidatedRootKind = pair.sidecar.isTrashed
                ? .historyAbsentTrash : .historyAbsentVisible
            let digest = sourceDigest(canonical)
            let binding = JournalLegacyValidatedImportBinding(
                sourceKind: .exactPair,
                sourceDigest: digest,
                sourceEventHash: nil,
                entryID: pair.entry.id,
                rootKind: kind,
                exactPairDigest: pair.pairDigest,
                verifiedCreatedAtMilliseconds: nil
            )
            let artifact = JournalLegacyShadowImportArtifact(
                sourceKind: .exactPair,
                event: event,
                canonicalLegacyEventBytes: canonical,
                canonicalSidecarBytes: pair.sidecarBytes,
                migrationRole: .visibleRoot,
                pairState: .complete,
                operationState: .complete,
                materializationState: .materialized,
                validatedInventoryBinding: binding
            )
            artifacts.append(artifact)
            bindings.append(binding)
            historyAbsentPairSources[pair.entry.revision] = BaseSource(
                sourceDigest: digest,
                event: event,
                canonicalBytes: canonical,
                isVisible: true
            )
        }

        let headHashes = Set(graph.heads.map(\.eventHash))
        var graphBaseSources: [Revision: [BaseSource]] = [:]
        for event in graph.events {
            guard case .snapshot(let content) = event.payload,
                  let raw = rawEventByHash[event.selfHash] else { continue }
            let reconstructed: VersionedEntry
            do {
                reconstructed = try content.reconstructedVersionedEntry(
                    entryID: event.entryID
                )
            } catch {
                throw JournalLegacyValidatedInventoryError.invalidBranchGraph
            }
            graphBaseSources[reconstructed.revision, default: []].append(
                BaseSource(
                    sourceDigest: sourceDigest(raw.canonicalBytes),
                    event: event,
                    canonicalBytes: raw.canonicalBytes,
                    isVisible: headHashes.contains(event.selfHash)
                )
            )
        }

        var draftDescriptors: [JournalLegacyValidatedDraftDescriptor] = []
        var anchorDigests = Set<String>()
        var editorRootIDs = Set<JournalRootID>()
        for rawDraft in rawDrafts {
            let draft = try validatedDraft(rawDraft)
            if let rootID = draft.rootID { editorRootIDs.insert(rootID) }
            let disposition: JournalLegacyValidatedDraftBaseDisposition
            var baseSourceDigest: String?
            if let revision = draft.baseRevision {
                var candidates = graphBaseSources[revision] ?? []
                if let pairSource = historyAbsentPairSources[revision] {
                    candidates.append(pairSource)
                }
                guard candidates.count <= 1 else {
                    throw JournalLegacyValidatedInventoryError.ambiguousDraftBase
                }
                if let source = candidates.first {
                    baseSourceDigest = source.sourceDigest
                    if source.isVisible {
                        disposition = .visibleRoot
                    } else {
                        disposition = .draftBaseAnchor
                        if anchorDigests.insert(source.sourceDigest).inserted {
                            guard case .snapshot(let content) = source.event.payload else {
                                throw JournalLegacyValidatedInventoryError.invalidDraft
                            }
                            let anchorBinding =
                                JournalLegacyValidatedImportBinding(
                                    sourceKind: .draftBaseAnchor,
                                    sourceDigest: source.sourceDigest,
                                    sourceEventHash: source.event.selfHash,
                                    entryID: source.event.entryID,
                                    rootKind: .draftBaseAnchor,
                                    exactPairDigest: nil,
                                    verifiedCreatedAtMilliseconds: nil
                                )
                            artifacts.append(
                                JournalLegacyShadowImportArtifact(
                                    sourceKind: .draftBaseAnchor,
                                    event: source.event,
                                    canonicalLegacyEventBytes: source.canonicalBytes,
                                    canonicalSidecarBytes:
                                        content.canonicalSidecarJSON,
                                    migrationRole: .draftBaseAnchor,
                                    pairState: .complete,
                                    operationState: .complete,
                                    materializationState: .materialized,
                                    validatedInventoryBinding: anchorBinding
                                )
                            )
                            bindings.append(anchorBinding)
                        }
                    }
                } else {
                    disposition = .manualRecoveryRequired
                }
            } else {
                disposition = .unbound
            }
            draftDescriptors.append(
                JournalLegacyValidatedDraftDescriptor(
                    draftKind: draft.kind,
                    draftDigest: draft.digest,
                    generation: draft.generation,
                    entryID: draft.entryID,
                    baseDisposition: disposition,
                    baseSourceDigest: baseSourceDigest
                )
            )
        }
        guard editorRootIDs.count <= 1 else {
            throw JournalLegacyValidatedInventoryError.invalidDraft
        }

        artifacts.sort { artifactSortKey($0) < artifactSortKey($1) }
        bindings.sort { bindingSortKey($0) < bindingSortKey($1) }
        draftDescriptors.sort { $0.draftDigest < $1.draftDigest }
        quarantines.sort {
            $0.candidateEvidenceDigest < $1.candidateEvidenceDigest
        }
        do {
            _ = try JournalLegacyShadowImportHandoff.freeze(
                artifacts: artifacts,
                journalNamespaceID: String(repeating: "1", count: 64),
                migrationEpochDigest: String(repeating: "2", count: 64),
                migrationSeedDigest: String(repeating: "3", count: 64),
                sourceProtocolVersion: 4
            )
        } catch {
            throw JournalLegacyValidatedInventoryError.importerArtifactRejected
        }

        let rawEventDescriptors = rawEventByHash.values.map {
            RawEventDescriptor(
                eventHash: $0.event.selfHash,
                canonicalDigest: sourceDigest($0.canonicalBytes)
            )
        }.sorted { $0.eventHash < $1.eventHash }
        let pairDescriptors = rawPairs.map {
            RawPairDescriptor(
                locatorDigest: locatorDigest($0.locator),
                evidenceDigest: $0.evidenceDigest
            )
        }.sorted { $0.evidenceDigest < $1.evidenceDigest }
        let fingerprintMaterial = FingerprintMaterial(
            rawEvents: rawEventDescriptors,
            rawPairs: pairDescriptors,
            bindings: bindings,
            drafts: draftDescriptors,
            quarantines: quarantines
        )
        let fingerprint = JournalLegacyValidatedInventoryCodec.digest(
            domain: "LocalJournal.LegacyInventory.FullSource.v1",
            data: try JournalLegacyValidatedInventoryCodec.encode(
                fingerprintMaterial
            )
        )
        return Self(
            sourceFingerprint: fingerprint,
            importerArtifacts: artifacts,
            bindings: bindings,
            drafts: draftDescriptors,
            quarantines: quarantines
        )
    }

    private struct ValidatedPair {
        let entry: VersionedEntry
        let sidecar: JournalSidecar
        let markdownBytes: Data
        let sidecarBytes: Data
        let pairDigest: String
    }

    private struct BaseSource {
        let sourceDigest: String
        let event: JournalEntryBranchEvent
        let canonicalBytes: Data
        let isVisible: Bool
    }

    private struct ValidatedDraft {
        let kind: JournalLegacyValidatedDraftKind
        let digest: String
        let generation: UInt64
        let entryID: EntryID?
        let baseRevision: Revision?
        let rootID: JournalRootID?
    }

    private static func validatePair(
        _ candidate: JournalLegacyRawExactPairCandidate
    ) throws -> ValidatedPair {
        guard let markdown = candidate.markdownBytes,
              let sidecarBytes = candidate.sidecarBytes else {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        switch JournalLegacyShadowImporter.classifySidecar(sidecarBytes) {
        case .unsupportedFuture(let version):
            throw JournalLegacyValidatedInventoryError
                .unsupportedFutureSidecar(version)
        case .corrupt:
            throw JournalLegacyValidatedInventoryError.invalidPair
        case .supportedV1, .supportedV2, .supportedV3:
            break
        }
        let sidecar = try decodedSidecar(sidecarBytes)
        let entryID: EntryID
        do {
            entryID = try sidecar.resolvedLogicalEntryID(for: candidate.locator)
        } catch {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        let storedID = sidecar.entryID.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard (storedID.isEmpty && sidecar.revision.isLegacy)
                || storedID == candidate.locator.storageBasename,
              sidecar.date == candidate.locator.dateString else {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        let decoded: DecodedJournalMarkdown
        do {
            decoded = try JournalMarkdownCodec.decode(
                markdown,
                expectedEntryID: sidecar.revision.isLegacy ? nil : entryID,
                expectedRevision: sidecar.revision,
                expectedBodyDigest: sidecar.markdownBodyDigest
            )
        } catch {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        let digest = exactPairDigest(markdown: markdown, sidecar: sidecarBytes)
        let revision: Revision
        do {
            if sidecar.revision.isLegacy {
                revision = try .legacy(
                    entryID: entryID,
                    locator: candidate.locator,
                    observedDigest: digest
                )
            } else {
                revision = try Revision(
                    entryID: entryID,
                    locator: candidate.locator,
                    persistedRevision: sidecar.revision,
                    observedDigest: digest
                )
            }
        } catch {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        guard let date = DateFormatting.day(from: candidate.locator.dateString) else {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        return ValidatedPair(
            entry: VersionedEntry(
                id: entryID,
                entry: JournalEntry(
                    date: date,
                    body: decoded.body,
                    sidecar: sidecar,
                    entryID: candidate.locator.storageBasename
                ),
                revision: revision,
                locator: candidate.locator
            ),
            sidecar: sidecar,
            markdownBytes: markdown,
            sidecarBytes: sidecarBytes,
            pairDigest: digest
        )
    }

    private static func pairMatchesHead(
        _ pair: ValidatedPair,
        head: JournalEntryBranchHead
    ) throws -> Bool {
        guard case .snapshot(let content) = head.event.payload else {
            return false
        }
        let reconstructed = try content.reconstructedVersionedEntry(
            entryID: head.entryID
        )
        return reconstructed.id == pair.entry.id
            && reconstructed.locator == pair.entry.locator
            && reconstructed.revision == pair.entry.revision
            && reconstructed.entry.body == pair.entry.entry.body
            && content.canonicalSidecarJSON == pair.sidecarBytes
    }

    private static func validatedDraft(
        _ evidence: JournalLegacyRawDraftEvidence
    ) throws -> ValidatedDraft {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        switch evidence {
        case .firstInstall(let record):
            do {
                try JournalFirstInstallDraftStore.validate(record)
            } catch {
                throw JournalLegacyValidatedInventoryError.invalidDraft
            }
            if let commit = record.canonicalCommit {
                guard commit.revision.entryID == record.entryID,
                      commit.storageID == commit.revision.locator.storageBasename
                else {
                    throw JournalLegacyValidatedInventoryError.invalidDraft
                }
            }
            let bytes = try encoder.encode(record)
            return ValidatedDraft(
                kind: .firstInstall,
                digest: draftDigest(bytes),
                generation: record.generation,
                entryID: record.entryID,
                baseRevision: record.canonicalCommit?.revision,
                rootID: nil
            )
        case .editorRecovery(let record):
            let finite = record.date.timeIntervalSinceReferenceDate.isFinite
                && record.updatedAt.timeIntervalSinceReferenceDate.isFinite
            guard record.generation > 0,
                  finite,
                  record.title.utf8.count <= 64 * 1_024,
                  record.body.utf8.count <= 1_024 * 1_024 else {
                throw JournalLegacyValidatedInventoryError.invalidDraft
            }
            switch (record.entryID, record.baseRevision) {
            case (nil, nil), (.some, nil):
                break
            case let (.some(entryID), .some(revision))
                where entryID == revision.entryID:
                break
            default:
                throw JournalLegacyValidatedInventoryError.invalidDraft
            }
            let bytes = try encoder.encode(record)
            return ValidatedDraft(
                kind: .editorRecovery,
                digest: draftDigest(bytes),
                generation: record.generation,
                entryID: record.entryID,
                baseRevision: record.baseRevision,
                rootID: record.rootID
            )
        }
    }

    private static func decodedSidecar(_ data: Data) throws -> JournalSidecar {
        let persisted = JSONDecoder()
        persisted.dateDecodingStrategy = .iso8601
        if let value = try? persisted.decode(JournalSidecar.self, from: data) {
            return value
        }
        let legacy = JSONDecoder()
        legacy.dateDecodingStrategy = .deferredToDate
        guard let value = try? legacy.decode(JournalSidecar.self, from: data) else {
            throw JournalLegacyValidatedInventoryError.invalidPair
        }
        return value
    }

    private static func quarantineReasonMatches(
        _ reason: JournalLegacyQuarantineReason,
        candidate: JournalLegacyRawExactPairCandidate
    ) -> Bool {
        switch reason {
        case .missingMarkdownRetained:
            return candidate.markdownBytes == nil && candidate.sidecarBytes != nil
        case .missingSidecarRetained:
            return candidate.markdownBytes != nil && candidate.sidecarBytes == nil
        case .invalidPairRetained:
            return candidate.markdownBytes != nil && candidate.sidecarBytes != nil
        }
    }

    private static func exactPairDigest(
        markdown: Data,
        sidecar: Data
    ) -> String {
        var combined = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &combined)
        combined.append(markdown)
        appendLength(sidecar.count, to: &combined)
        combined.append(sidecar)
        return JournalMarkdownCodec.bodyDigest(for: combined)
    }

    private static func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private static func sourceDigest(_ bytes: Data) -> String {
        JournalLegacyValidatedInventoryCodec.digest(
            domain: "LocalJournal.LegacyManaged.Source.v1",
            data: bytes
        )
    }

    private static func draftDigest(_ bytes: Data) -> String {
        JournalLegacyValidatedInventoryCodec.digest(
            domain: "LocalJournal.LegacyInventory.Draft.v1",
            data: bytes
        )
    }

    private static func locatorDigest(_ locator: StorageLocator) -> String {
        var material = Data()
        JournalLegacyValidatedInventoryCodec.append(locator.dateString, to: &material)
        JournalLegacyValidatedInventoryCodec.append(
            locator.storageBasename,
            to: &material
        )
        return JournalLegacyValidatedInventoryCodec.digest(
            domain: "LocalJournal.LegacyInventory.Locator.v1",
            data: material
        )
    }

    private static func milliseconds(_ date: Date) throws -> Int64 {
        let seconds = date.timeIntervalSince1970
        let value = seconds * 1_000
        guard seconds.isFinite, seconds >= 0, value <= Double(Int64.max) else {
            throw JournalLegacyValidatedInventoryError.invalidCreatedAtEvidence
        }
        return Int64(value.rounded(.toNearestOrAwayFromZero))
    }

    private static func artifactSortKey(
        _ artifact: JournalLegacyShadowImportArtifact
    ) -> String {
        [
            artifact.sourceKind.rawValue,
            sourceDigest(artifact.canonicalLegacyEventBytes),
            artifact.migrationRole.rawValue,
        ].joined(separator: "\u{0}")
    }

    private static func bindingSortKey(
        _ binding: JournalLegacyValidatedImportBinding
    ) -> String {
        [binding.sourceKind.rawValue, binding.sourceDigest]
            .joined(separator: "\u{0}")
    }

    private struct RawEventDescriptor: Codable {
        let eventHash: String
        let canonicalDigest: String
    }

    private struct RawPairDescriptor: Codable {
        let locatorDigest: String
        let evidenceDigest: String
    }

    private struct FingerprintMaterial: Codable {
        let rawEvents: [RawEventDescriptor]
        let rawPairs: [RawPairDescriptor]
        let bindings: [JournalLegacyValidatedImportBinding]
        let drafts: [JournalLegacyValidatedDraftDescriptor]
        let quarantines: [JournalLegacyValidatedQuarantineDescriptor]
    }
}

private enum JournalLegacyValidatedInventoryCodec {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func digest(domain: String, data: Data) -> String {
        var scoped = Data(domain.utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    static func append(_ value: String, to data: inout Data) {
        let bytes = Data(value.utf8)
        var count = UInt64(bytes.count).bigEndian
        Swift.withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        data.append(bytes)
    }
}
