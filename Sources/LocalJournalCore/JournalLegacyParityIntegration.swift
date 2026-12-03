import CryptoKit
import Foundation
import SQLite3

public struct JournalLegacyParityIntegrationResult: Equatable, Sendable {
    public let report: JournalLegacyParityReport
    public let receipt: JournalLegacyParityScanReceipt?

    public init(
        report: JournalLegacyParityReport,
        receipt: JournalLegacyParityScanReceipt?
    ) {
        self.report = report
        self.receipt = receipt
    }
}

extension JournalManagedStore {
    public func evaluateLegacyParity(
        inventory: JournalLegacyValidatedInventory,
        sourceFingerprint: JournalLegacySourceFingerprint,
        frozenSearchCorpus: [String],
        managedTargetIntegrityGeneration: Int64
    ) throws -> JournalLegacyParityIntegrationResult {
        let evaluator = JournalLegacyParityIntegrationEvaluator(
            database: try legacyParityDatabaseHandle()
        )
        return try evaluator.evaluate(
            inventory: inventory,
            sourceFingerprint: sourceFingerprint,
            frozenSearchCorpus: frozenSearchCorpus,
            managedTargetIntegrityGeneration: managedTargetIntegrityGeneration
        )
    }
}

private struct JournalLegacyParityIntegrationEvaluator {
    private let database: OpaquePointer

    init(database: OpaquePointer) {
        self.database = database
    }

    func evaluate(
        inventory: JournalLegacyValidatedInventory,
        sourceFingerprint: JournalLegacySourceFingerprint,
        frozenSearchCorpus: [String],
        managedTargetIntegrityGeneration: Int64
    ) throws -> JournalLegacyParityIntegrationResult {
        let scope = try loadScopeAndLedger()
        let sourceRoots = try loadSourceRoots(inventory)
        let targetRoots = try loadTargetRoots()
        let targetBySource = Dictionary(
            grouping: targetRoots,
            by: \.sourceDigest
        )
        let sourceProjections = expectedProjections(sourceRoots)
        let targetProjections = try loadTargetProjections(
            targetRoots: targetRoots
        )
        let targetFTS = try loadFTSRows()
        let targetConflicts = try loadConflictEntryIDs()
        let expectedHashBySource = try loadExpectedEventHashesBySource()

        let fingerprintBound = sourceFingerprint.canonicalListingDigest
                == inventory.sourceFingerprint
            && scope.legacyRootFingerprint == inventory.sourceFingerprint
        var measurements: [JournalLegacyParityMeasurement] = []

        let sourceLogicalIDs = Array(
            Set(sourceRoots.filter { !$0.isAnchor }.map(\.entryID))
        ).sorted()
        let targetLogicalIDs = Array(
            Set(targetRoots.filter { !$0.isAnchor }.map(\.entryID))
        ).sorted()
        measurements.append(try exactMeasurement(
            .completeLogicalEntryIDSets,
            source: sourceLogicalIDs,
            target: targetLogicalIDs,
            additionalMatch: fingerprintBound
        ))

        measurements.append(try exactMeasurement(
            .lifecycleSets,
            source: lifecycleRecords(sourceRoots),
            target: lifecycleRecords(targetRoots),
            additionalMatch: fingerprintBound
        ))

        let sourceTopology = sourceRoots.filter { !$0.isAnchor }.map {
            "\($0.entryID)|\($0.sourceDigest)"
        }.sorted()
        let targetTopology = targetRoots.filter { !$0.isAnchor && $0.isHead }.map {
            "\($0.entryID)|\($0.sourceDigest)"
        }.sorted()
        measurements.append(try exactMeasurement(
            .visibleRootTopology,
            source: sourceTopology,
            target: targetTopology,
            additionalMatch: fingerprintBound
        ))

        let sourceMappings = inventory.bindings.map { binding in
            let expectedHash = expectedHashBySource[binding.sourceDigest] ?? "missing"
            return "\(sourceKindCode(binding.sourceKind))|\(binding.sourceDigest)|\(expectedHash)"
        }.sorted()
        let targetMappings = targetRoots.map {
            "\($0.sourceKind)|\($0.sourceDigest)|\($0.eventHash)"
        }.sorted()
        let mappingsExact = sourceMappings == targetMappings
        measurements.append(try exactMeasurement(
            .sourceManagedEventMappings,
            source: sourceMappings,
            target: targetMappings,
            additionalMatch: fingerprintBound
        ))

        let sourceText = rootTextRecords(sourceRoots)
            + projectionTextRecords(sourceProjections)
        let targetText = rootTextRecords(targetRoots)
            + projectionTextRecords(targetProjections)
        measurements.append(try exactMeasurement(
            .exactTitleBodyBytes,
            source: sourceText.sorted(),
            target: targetText.sorted(),
            additionalMatch: fingerprintBound
        ))

        let sourceDays = projectionDayRecords(sourceProjections)
        let targetDays = projectionDayRecords(targetProjections)
        measurements.append(try translatedMeasurement(
            .journalDayExportLocatorTransform,
            contract: .managedExportLocatorV1,
            source: sourceDays,
            target: targetDays,
            semanticallyEqual: sourceDays == targetDays && fingerprintBound
        ))

        let pairSources = inventory.bindings.compactMap { binding -> String? in
            guard let pair = binding.exactPairDigest else { return nil }
            return "\(binding.sourceDigest)|\(pair)"
        }.sorted()
        let pairTargets = inventory.bindings.compactMap { binding -> String? in
            guard binding.exactPairDigest != nil,
                  let target = targetBySource[binding.sourceDigest],
                  target.count == 1 else { return nil }
            return "\(binding.sourceDigest)|\(target[0].eventHash)"
        }.sorted()
        measurements.append(try translatedMeasurement(
            .sourcePairManagedTransformDigests,
            contract: .sourcePairToCanonicalManagedV1,
            source: pairSources,
            target: pairTargets,
            semanticallyEqual: pairSources.count == pairTargets.count
                && mappingsExact && fingerprintBound
        ))

        let revisionSources = inventory.bindings.map {
            "\($0.sourceDigest)|\($0.rootKind.rawValue)"
        }.sorted() + inventory.drafts.map {
            "draft|\($0.draftDigest)|\($0.baseSourceDigest ?? "unbound")"
        }.sorted()
        let revisionTargets = targetRoots.map {
            "\($0.sourceDigest)|\($0.eventHash)"
        }.sorted() + (try loadProtectedDraftBaseRecords())
        let protectedDraftCount = try protectedDraftCount()
        measurements.append(try translatedMeasurement(
            .legacyRevisionResolution,
            contract: .legacyRevisionToManagedHeadV1,
            source: revisionSources,
            target: revisionTargets,
            semanticallyEqual: mappingsExact
                && inventory.drafts.count == protectedDraftCount
                && fingerprintBound
        ))

        measurements.append(try exactMeasurement(
            .starPinHideMediaStableKeyState,
            source: mediaRecords(sourceRoots),
            target: mediaRecords(targetRoots),
            additionalMatch: fingerprintBound
        ))

        measurements.append(try exactMeasurement(
            .createdAtProvenance,
            source: createdAtRecords(sourceRoots),
            target: createdAtRecords(targetRoots),
            additionalMatch: fingerprintBound
        ))

        let sourceOperations = sourceRoots.map {
            "\($0.sourceDigest)|1|0"
        }.sorted()
        let targetOperations = targetRoots.map {
            "\($0.sourceDigest)|\($0.operationKind)|\($0.memberCount)|\($0.syncOutboxCount)"
        }.sorted()
        let normalizedTargetOperations = targetRoots.map {
            "\($0.sourceDigest)|\($0.memberCount)|\($0.syncOutboxCount)"
        }.sorted()
        measurements.append(try exactMeasurement(
            .operationMembershipSemantics,
            source: sourceOperations,
            target: normalizedTargetOperations,
            additionalMatch: targetOperations.allSatisfy { $0.contains("|1|1|0") }
                && fingerprintBound
        ))

        let sourceConflictEntries = conflictEntryIDs(sourceRoots)
        let targetConflictRecords = targetConflicts.sorted()
        measurements.append(try exactMeasurement(
            .conflictCanonicalDivergenceState,
            source: sourceConflictEntries,
            target: targetConflictRecords,
            additionalMatch: fingerprintBound
        ))

        measurements.append(try exactMeasurement(
            .timelineOrdering,
            source: timelineRecords(sourceProjections),
            target: timelineRecords(targetProjections),
            additionalMatch: fingerprintBound
        ))

        let sourceSearch = searchRecords(
            projections: sourceProjections,
            corpus: frozenSearchCorpus
        )
        let targetSearch = searchRecords(
            projections: targetFTS,
            corpus: frozenSearchCorpus
        )
        measurements.append(try exactMeasurement(
            .searchResultSets,
            source: sourceSearch,
            target: targetSearch,
            additionalMatch: fingerprintBound
        ))

        let report = try JournalLegacyParityReport(measurements: measurements)
        let context = try JournalLegacyParityScanContext(
            namespaceID: scope.namespaceID,
            migrationEpochDigest: scope.migrationEpoch,
            frozenManifestDigest: scope.migrationManifestDigest,
            managedTargetIntegrityGeneration: managedTargetIntegrityGeneration
        )
        let receipt: JournalLegacyParityScanReceipt? =
            report.unexplainedMismatchCount == 0 && fingerprintBound
            ? try JournalLegacyParityScanReceipt(
                context: context,
                sourceFingerprint: sourceFingerprint,
                report: report
            )
            : nil
        return JournalLegacyParityIntegrationResult(
            report: report,
            receipt: receipt
        )
    }

    private func exactMeasurement(
        _ dimension: JournalLegacyParityDimension,
        source: [String],
        target: [String],
        additionalMatch: Bool
    ) throws -> JournalLegacyParityMeasurement {
        let sourceDigest = digest(
            domain: "LocalJournal.LegacyParity.Integration.\(dimension.rawValue).v1",
            records: source
        )
        let targetDigest = digest(
            domain: "LocalJournal.LegacyParity.Integration.\(dimension.rawValue).v1",
            records: target
        )
        let matches = source == target && additionalMatch
        let adjustedTarget = matches ? targetDigest : mismatchDigest(
            targetDigest,
            dimension: dimension
        )
        return try JournalLegacyParityMeasurement(
            dimension: dimension,
            sourceCount: source.count,
            targetCount: target.count,
            sourceDigest: sourceDigest,
            targetDigest: adjustedTarget,
            status: matches ? .exact : .unexplainedMismatch
        )
    }

    private func translatedMeasurement(
        _ dimension: JournalLegacyParityDimension,
        contract: JournalLegacyApprovedTranslationContract,
        source: [String],
        target: [String],
        semanticallyEqual: Bool
    ) throws -> JournalLegacyParityMeasurement {
        let sourceDigest = digest(
            domain: "LocalJournal.LegacyParity.Translation.Source.\(dimension.rawValue).v1",
            records: source
        )
        let targetDigest = digest(
            domain: "LocalJournal.LegacyParity.Translation.Target.\(dimension.rawValue).v1",
            records: target
        )
        return try JournalLegacyParityMeasurement(
            dimension: dimension,
            sourceCount: source.count,
            targetCount: target.count,
            sourceDigest: sourceDigest,
            targetDigest: targetDigest,
            status: semanticallyEqual
                ? .approvedTranslation(contract: contract)
                : .unexplainedMismatch
        )
    }

    private func digest(domain: String, records: [String]) -> String {
        var material = Data(domain.utf8)
        material.append(0)
        for record in records {
            var length = UInt64(record.utf8.count).bigEndian
            withUnsafeBytes(of: &length) { material.append(contentsOf: $0) }
            material.append(Data(record.utf8))
        }
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func mismatchDigest(
        _ targetDigest: String,
        dimension: JournalLegacyParityDimension
    ) -> String {
        digest(
            domain: "LocalJournal.LegacyParity.Mismatch.\(dimension.rawValue).v1",
            records: [targetDigest]
        )
    }

    private func fieldDigest(_ value: String) -> String {
        digest(
            domain: "LocalJournal.LegacyParity.Field.v1",
            records: [value]
        )
    }

    private func loadScopeAndLedger() throws -> ScopeEvidence {
        let statement = try prepare("""
            SELECT j.namespace_id, j.migration_epoch,
                   j.legacy_root_fingerprint, m.cursor
            FROM journal_scope j
            JOIN migration_ledger m
              ON m.namespace_id = j.namespace_id
             AND m.migration_epoch = j.migration_epoch
            """)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        let ledger = try JournalLegacyShadowImportLedger.decodeCanonicalJSONData(
            columnData(statement, 3)
        )
        return ScopeEvidence(
            namespaceID: try columnText(statement, 0),
            migrationEpoch: try columnText(statement, 1),
            legacyRootFingerprint: try columnText(statement, 2),
            migrationManifestDigest: ledger.migrationManifestDigest
        )
    }

    private func loadSourceRoots(
        _ inventory: JournalLegacyValidatedInventory
    ) throws -> [ParityRoot] {
        let bindingByDigest = Dictionary(
            uniqueKeysWithValues: inventory.bindings.map {
                ($0.sourceDigest, $0)
            }
        )
        return try inventory.importerArtifacts.map { artifact in
            let sourceDigest = legacySourceDigest(
                artifact.canonicalLegacyEventBytes
            )
            guard let binding = bindingByDigest[sourceDigest] else {
                throw JournalManagedStoreError.operationEvidenceMismatch
            }
            switch artifact.event.payload {
            case .snapshot(let content):
                let sidecar = try decodeSidecar(content.canonicalSidecarJSON)
                return ParityRoot(
                    sourceKind: sourceKindCode(binding.sourceKind),
                    sourceDigest: sourceDigest,
                    eventHash: "source",
                    entryID: binding.entryID.description,
                    rootKind: binding.rootKind,
                    isAnchor: binding.rootKind == .draftBaseAnchor,
                    isHead: binding.rootKind != .draftBaseAnchor,
                    title: sidecar.title,
                    body: content.markdownBody,
                    journalDay: content.locator.dateString,
                    updatedAtMilliseconds: milliseconds(sidecar.updatedAt),
                    isStarred: sidecar.isStarred,
                    isTrashed: sidecar.isTrashed,
                    isTombstone: false,
                    mediaCount: sidecar.mediaRefs.count,
                    pinnedCount: sidecar.pinnedMedia.count,
                    hiddenCount: sidecar.hiddenMedia.count,
                    mediaKinds: sidecar.mediaRefs.map {
                        portableMediaKindCode($0.mediaType)
                    }.sorted(),
                    createdAtMilliseconds: binding.verifiedCreatedAtMilliseconds,
                    createdAtProvenance: binding.verifiedCreatedAtMilliseconds == nil ? 0 : 3,
                    operationKind: 1,
                    memberCount: 1,
                    syncOutboxCount: 0
                )
            case .tombstone:
                return ParityRoot(
                    sourceKind: sourceKindCode(binding.sourceKind),
                    sourceDigest: sourceDigest,
                    eventHash: "source",
                    entryID: binding.entryID.description,
                    rootKind: binding.rootKind,
                    isAnchor: false,
                    isHead: true,
                    title: "",
                    body: "",
                    journalDay: nil,
                    updatedAtMilliseconds: 0,
                    isStarred: false,
                    isTrashed: false,
                    isTombstone: true,
                    mediaCount: 0,
                    pinnedCount: 0,
                    hiddenCount: 0,
                    mediaKinds: [],
                    createdAtMilliseconds: nil,
                    createdAtProvenance: 0,
                    operationKind: 1,
                    memberCount: 1,
                    syncOutboxCount: 0
                )
            }
        }
    }

    private func loadTargetRoots() throws -> [ParityRoot] {
        let statement = try prepare("""
            SELECT a.source_kind, a.source_digest, a.managed_event_hash,
                   e.canonical_event, o.operation_kind,
                   (SELECT COUNT(*) FROM operation_members m
                    WHERE m.namespace_id = e.namespace_id
                      AND m.operation_id = e.operation_id),
                   (SELECT COUNT(*) FROM sync_outbox s
                    WHERE s.namespace_id = e.namespace_id
                      AND s.operation_id = e.operation_id),
                   (SELECT COUNT(*) FROM entry_head_candidates h
                    WHERE h.namespace_id = e.namespace_id
                      AND h.entry_id = e.entry_id
                      AND h.event_hash = e.event_hash)
            FROM legacy_import_artifacts a
            JOIN event_nodes e
              ON e.namespace_id = a.namespace_id
             AND e.event_hash = a.managed_event_hash
            JOIN operations o
              ON o.namespace_id = e.namespace_id
             AND o.operation_id = e.operation_id
            ORDER BY a.source_kind, a.source_digest
            """)
        defer { sqlite3_finalize(statement) }
        var values: [ParityRoot] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            let sourceKind = Int(sqlite3_column_int64(statement, 0))
            let sourceDigest = try columnText(statement, 1)
            let eventHash = try columnText(statement, 2)
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                columnData(statement, 3)
            )
            let headCount = Int(sqlite3_column_int64(statement, 7))
            let rootKind: JournalLegacyValidatedRootKind
            if sourceKind == 3 {
                rootKind = .draftBaseAnchor
            } else if case .tombstone = event.payload {
                rootKind = .tombstone
            } else {
                rootKind = .visible
            }
            switch event.payload {
            case .snapshot(let snapshot):
                values.append(ParityRoot(
                    sourceKind: sourceKind,
                    sourceDigest: sourceDigest,
                    eventHash: eventHash,
                    entryID: event.entryID.description,
                    rootKind: rootKind,
                    isAnchor: sourceKind == 3,
                    isHead: headCount == 1,
                    title: snapshot.title,
                    body: snapshot.body,
                    journalDay: snapshot.journalDay,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: snapshot.isStarred,
                    isTrashed: snapshot.isTrashed,
                    isTombstone: false,
                    mediaCount: snapshot.portableMediaReferences.count,
                    pinnedCount: snapshot.pinnedPortableMediaIDs.count,
                    hiddenCount: snapshot.hiddenPortableMediaIDs.count,
                    mediaKinds: snapshot.portableMediaReferences
                        .map { $0.kind.rawValue }.sorted(),
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: provenanceCode(snapshot.createdAtProvenance),
                    operationKind: Int(sqlite3_column_int64(statement, 4)),
                    memberCount: Int(sqlite3_column_int64(statement, 5)),
                    syncOutboxCount: Int(sqlite3_column_int64(statement, 6))
                ))
            case .tombstone:
                values.append(ParityRoot(
                    sourceKind: sourceKind,
                    sourceDigest: sourceDigest,
                    eventHash: eventHash,
                    entryID: event.entryID.description,
                    rootKind: .tombstone,
                    isAnchor: false,
                    isHead: headCount == 1,
                    title: "",
                    body: "",
                    journalDay: nil,
                    updatedAtMilliseconds: 0,
                    isStarred: false,
                    isTrashed: false,
                    isTombstone: true,
                    mediaCount: 0,
                    pinnedCount: 0,
                    hiddenCount: 0,
                    mediaKinds: [],
                    createdAtMilliseconds: nil,
                    createdAtProvenance: 0,
                    operationKind: Int(sqlite3_column_int64(statement, 4)),
                    memberCount: Int(sqlite3_column_int64(statement, 5)),
                    syncOutboxCount: Int(sqlite3_column_int64(statement, 6))
                ))
            }
        }
        let headCounts = Dictionary(grouping: values.filter(\.isHead), by: \.entryID)
        return values.map { value in
            guard !value.isAnchor,
                  (headCounts[value.entryID]?.count ?? 0) > 1,
                  !value.isTombstone || (headCounts[value.entryID]?.count ?? 0) > 1 else {
                return value
            }
            var copy = value
            copy.rootKind = .conflict
            return copy
        }
    }

    private func expectedProjections(
        _ roots: [ParityRoot]
    ) -> [ParityProjection] {
        Dictionary(grouping: roots.filter { !$0.isAnchor }, by: \.entryID)
            .map { entryID, candidates in
                if candidates.count > 1 {
                    let days = Set(candidates.compactMap(\.journalDay))
                    return ParityProjection(
                        entryID: entryID,
                        selectedSourceDigest: nil,
                        title: "",
                        body: "",
                        journalDay: days.count == 1 ? days.first : nil,
                        updatedAtMilliseconds:
                            candidates.map(\.updatedAtMilliseconds).max() ?? 0,
                        isStarred: false,
                        lifecycleState: 3,
                        conflictState: 1
                    )
                }
                let root = candidates[0]
                return ParityProjection(
                    entryID: entryID,
                    selectedSourceDigest: root.sourceDigest,
                    title: root.title,
                    body: root.body,
                    journalDay: root.journalDay,
                    updatedAtMilliseconds: root.updatedAtMilliseconds,
                    isStarred: root.isStarred,
                    lifecycleState: root.isTombstone ? 2 : (root.isTrashed ? 1 : 0),
                    conflictState: 0
                )
            }.sorted { $0.entryID < $1.entryID }
    }

    private func loadTargetProjections(
        targetRoots: [ParityRoot]
    ) throws -> [ParityProjection] {
        let sourceByHash = Dictionary(
            uniqueKeysWithValues: targetRoots.map { ($0.eventHash, $0.sourceDigest) }
        )
        let statement = try prepare("""
            SELECT entry_id, selected_event_hash, journal_day,
                   title, body, updated_at_ms, is_starred,
                   lifecycle_state, conflict_state
            FROM entry_projection
            ORDER BY entry_id
            """)
        defer { sqlite3_finalize(statement) }
        var values: [ParityProjection] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            let selectedHash = columnOptionalText(statement, 1)
            values.append(ParityProjection(
                entryID: try columnText(statement, 0),
                selectedSourceDigest: selectedHash.flatMap { sourceByHash[$0] },
                title: try columnText(statement, 3),
                body: try columnText(statement, 4),
                journalDay: columnOptionalText(statement, 2),
                updatedAtMilliseconds: sqlite3_column_int64(statement, 5),
                isStarred: sqlite3_column_int64(statement, 6) == 1,
                lifecycleState: Int(sqlite3_column_int64(statement, 7)),
                conflictState: Int(sqlite3_column_int64(statement, 8))
            ))
        }
        return values
    }

    private func loadFTSRows() throws -> [ParityProjection] {
        let statement = try prepare("""
            SELECT entry_id, title, body
            FROM managed_entry_fts
            ORDER BY entry_id
            """)
        defer { sqlite3_finalize(statement) }
        var values: [ParityProjection] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            values.append(ParityProjection(
                entryID: try columnText(statement, 0),
                selectedSourceDigest: nil,
                title: try columnText(statement, 1),
                body: try columnText(statement, 2),
                journalDay: nil,
                updatedAtMilliseconds: 0,
                isStarred: false,
                lifecycleState: 0,
                conflictState: 0
            ))
        }
        return values
    }

    private func loadConflictEntryIDs() throws -> [String] {
        let statement = try prepare("""
            SELECT DISTINCT entry_id FROM conflicts ORDER BY entry_id
            """)
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            values.append(try columnText(statement, 0))
        }
        return values
    }

    private func loadExpectedEventHashesBySource() throws -> [String: String] {
        let statement = try prepare("""
            SELECT event_hash, canonical_event
            FROM event_nodes WHERE source_kind = 1
            ORDER BY event_hash
            """)
        defer { sqlite3_finalize(statement) }
        var result: [String: String] = [:]
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            let hash = try columnText(statement, 0)
            let event = try JournalManagedEventV1.decodeCanonicalJSONData(
                columnData(statement, 1)
            )
            if let source = event.legacySourceDigest {
                result[source] = result[source] == nil ? hash : "duplicate"
            }
        }
        return result
    }

    private func loadProtectedDraftBaseRecords() throws -> [String] {
        let statement = try prepare("""
            SELECT draft_id, generation, COALESCE(base_head_set_digest, 'unbound')
            FROM protected_draft_generations
            ORDER BY draft_id, generation
            """)
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw sqliteError(step) }
            values.append(
                "draft|\(try columnText(statement, 0))|\(sqlite3_column_int64(statement, 1))|\(try columnText(statement, 2))"
            )
        }
        return values
    }

    private func protectedDraftCount() throws -> Int {
        let statement = try prepare(
            "SELECT COUNT(*) FROM protected_draft_generations"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw sqliteError(sqlite3_errcode(database))
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func lifecycleRecords(_ roots: [ParityRoot]) -> [String] {
        let headCounts = Dictionary(grouping: roots.filter { !$0.isAnchor }, by: \.entryID)
        return roots.filter { !$0.isAnchor }.map { root in
            let state: String
            if (headCounts[root.entryID]?.count ?? 0) > 1 {
                state = "conflict"
            } else if root.isTombstone {
                state = "tombstone"
            } else if root.isTrashed {
                state = "trash"
            } else {
                state = "active"
            }
            return "\(root.entryID)|\(root.sourceDigest)|\(state)"
        }.sorted()
    }

    private func rootTextRecords(_ roots: [ParityRoot]) -> [String] {
        roots.filter { !$0.isAnchor }.map {
            "r|\($0.sourceDigest)|\(fieldDigest($0.title))|\(fieldDigest($0.body))"
        }
    }

    private func projectionTextRecords(
        _ projections: [ParityProjection]
    ) -> [String] {
        projections.map {
            "p|\($0.entryID)|\($0.selectedSourceDigest ?? "conflict")|\(fieldDigest($0.title))|\(fieldDigest($0.body))"
        }
    }

    private func projectionDayRecords(
        _ projections: [ParityProjection]
    ) -> [String] {
        projections.map {
            "\($0.entryID)|\($0.journalDay ?? "none")|\($0.lifecycleState)|\($0.conflictState)"
        }.sorted()
    }

    private func mediaRecords(_ roots: [ParityRoot]) -> [String] {
        roots.filter { !$0.isAnchor && !$0.isTombstone }.map {
            "\($0.sourceDigest)|\($0.isStarred ? 1 : 0)|\($0.mediaCount)|\($0.pinnedCount)|\($0.hiddenCount)|\($0.mediaKinds.joined(separator: ","))"
        }.sorted()
    }

    private func createdAtRecords(_ roots: [ParityRoot]) -> [String] {
        roots.filter { !$0.isAnchor && !$0.isTombstone }.map {
            "\($0.sourceDigest)|\($0.createdAtMilliseconds.map(String.init) ?? "nil")|\($0.createdAtProvenance)"
        }.sorted()
    }

    private func conflictEntryIDs(_ roots: [ParityRoot]) -> [String] {
        Dictionary(grouping: roots.filter { !$0.isAnchor }, by: \.entryID)
            .filter { $0.value.count > 1 }
            .map(\.key)
            .sorted()
    }

    private func timelineRecords(
        _ projections: [ParityProjection]
    ) -> [String] {
        projections.sorted {
            if $0.updatedAtMilliseconds != $1.updatedAtMilliseconds {
                return $0.updatedAtMilliseconds > $1.updatedAtMilliseconds
            }
            return $0.entryID < $1.entryID
        }.enumerated().map {
            "\($0.offset)|\($0.element.entryID)|\($0.element.updatedAtMilliseconds)|\($0.element.lifecycleState)|\($0.element.conflictState)"
        }
    }

    private func searchRecords(
        projections: [ParityProjection],
        corpus: [String]
    ) -> [String] {
        let rows = projections.filter {
            $0.lifecycleState == 0 && $0.conflictState == 0
        }
        var records = rows.map {
            "row|\($0.entryID)|\(fieldDigest($0.title))|\(fieldDigest($0.body))"
        }
        for query in corpus.sorted() {
            let needle = query.lowercased()
            let matches = rows.filter {
                $0.title.lowercased().contains(needle)
                    || $0.body.lowercased().contains(needle)
            }.map(\.entryID).sorted()
            records.append(
                "query|\(fieldDigest(query))|\(matches.joined(separator: ","))"
            )
        }
        return records.sorted()
    }

    private func sourceKindCode(_ kind: JournalLegacyImportSourceKind) -> Int {
        switch kind {
        case .branchHead: return 0
        case .conflictHead: return 1
        case .exactPair: return 2
        case .draftBaseAnchor: return 3
        }
    }

    private func portableMediaKindCode(_ kind: JournalMediaType) -> String {
        switch kind {
        case .photo: return JournalPortableMediaKind.image.rawValue
        case .video: return JournalPortableMediaKind.video.rawValue
        case .unknown: return JournalPortableMediaKind.unknown.rawValue
        }
    }

    private func provenanceCode(
        _ provenance: JournalManagedCreatedAtProvenance
    ) -> Int {
        switch provenance {
        case .unknown: return 0
        case .nativeManagedCreate: return 1
        case .protectedDraftOrigin: return 2
        case .verifiedLegacyRootCreate: return 3
        }
    }

    private func legacySourceDigest(_ data: Data) -> String {
        var scoped = Data("LocalJournal.LegacyManaged.Source.v1".utf8)
        scoped.append(0)
        scoped.append(data)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func decodeSidecar(_ data: Data) throws -> JournalSidecar {
        let persisted = JSONDecoder()
        persisted.dateDecodingStrategy = .iso8601
        if let value = try? persisted.decode(JournalSidecar.self, from: data) {
            return value
        }
        let legacy = JSONDecoder()
        legacy.dateDecodingStrategy = .deferredToDate
        guard let value = try? legacy.decode(JournalSidecar.self, from: data) else {
            throw JournalManagedStoreError.operationEvidenceMismatch
        }
        return value
    }

    private func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw sqliteError(result)
        }
        return statement
    }

    private func columnText(
        _ statement: OpaquePointer,
        _ index: Int32
    ) throws -> String {
        guard let value = sqlite3_column_text(statement, index) else {
            throw sqliteError(SQLITE_CORRUPT)
        }
        return String(cString: value)
    }

    private func columnOptionalText(
        _ statement: OpaquePointer,
        _ index: Int32
    ) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let value = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: value)
    }

    private func columnData(_ statement: OpaquePointer, _ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let bytes = sqlite3_column_blob(statement, index) else {
            return Data()
        }
        return Data(bytes: bytes, count: count)
    }

    private func sqliteError(_ code: Int32) -> JournalManagedStoreError {
        .sqlite(code: code, diagnostic: .executeStatement)
    }
}

private struct ScopeEvidence {
    let namespaceID: String
    let migrationEpoch: String
    let legacyRootFingerprint: String
    let migrationManifestDigest: String
}

private struct ParityRoot {
    let sourceKind: Int
    let sourceDigest: String
    let eventHash: String
    let entryID: String
    var rootKind: JournalLegacyValidatedRootKind
    let isAnchor: Bool
    let isHead: Bool
    let title: String
    let body: String
    let journalDay: String?
    let updatedAtMilliseconds: Int64
    let isStarred: Bool
    let isTrashed: Bool
    let isTombstone: Bool
    let mediaCount: Int
    let pinnedCount: Int
    let hiddenCount: Int
    let mediaKinds: [String]
    let createdAtMilliseconds: Int64?
    let createdAtProvenance: Int
    let operationKind: Int
    let memberCount: Int
    let syncOutboxCount: Int
}

private struct ParityProjection {
    let entryID: String
    let selectedSourceDigest: String?
    let title: String
    let body: String
    let journalDay: String?
    let updatedAtMilliseconds: Int64
    let isStarred: Bool
    let lifecycleState: Int
    let conflictState: Int
}
