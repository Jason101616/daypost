import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyParityIntegrationTests: XCTestCase {
    func testCommittedInventoryProducesCompleteContentFreeParityReportAndReceipt() async throws {
        let fixture = try LegacyParityIntegrationFixture(label: "complete")
        defer { fixture.remove() }
        let store = try await fixture.createCommittedStore()

        let result = try await store.evaluateLegacyParity(
            inventory: fixture.inventory,
            sourceFingerprint: fixture.sourceFingerprint,
            frozenSearchCorpus: fixture.searchCorpus,
            managedTargetIntegrityGeneration: 1
        )

        XCTAssertEqual(
            Set(result.report.measurements.map(\.dimension)),
            Set(JournalLegacyParityDimension.allCases)
        )
        XCTAssertEqual(result.report.measurements.count, 14)
        let unexpectedDimensions = result.report.measurements.compactMap { measurement in
            measurement.status == .unexplainedMismatch
                ? measurement.dimension.rawValue
                : nil
        }.joined(separator: ",")
        XCTAssertEqual(
            result.report.unexplainedMismatchCount,
            0,
            "unexpected dimensions: \(unexpectedDimensions)"
        )
        guard let receipt = result.receipt else {
            await store.close()
            return XCTFail("A complete parity scan must issue a receipt")
        }
        XCTAssertEqual(receipt.reportDigest, result.report.reportDigest)
        XCTAssertEqual(receipt.sourceFingerprintDigest, fixture.sourceFingerprint.fingerprintDigest)
        XCTAssertEqual(receipt.namespaceID, fixture.namespaceID)
        XCTAssertEqual(receipt.migrationEpochDigest, fixture.migrationEpochDigest)
        XCTAssertEqual(receipt.managedTargetIntegrityGeneration, 1)

        for dimension in JournalLegacyParityDimension.allCases {
            let measurement = try measurement(dimension, in: result.report)
            switch dimension {
            case .journalDayExportLocatorTransform:
                XCTAssertEqual(
                    measurement.status,
                    .approvedTranslation(contract: .managedExportLocatorV1)
                )
            case .sourcePairManagedTransformDigests:
                XCTAssertEqual(
                    measurement.status,
                    .approvedTranslation(contract: .sourcePairToCanonicalManagedV1)
                )
            case .legacyRevisionResolution:
                XCTAssertEqual(
                    measurement.status,
                    .approvedTranslation(contract: .legacyRevisionToManagedHeadV1)
                )
            default:
                XCTAssertEqual(measurement.status, .exact, "dimension \(dimension)")
            }
        }

        // The historical base is part of source-to-managed mapping and revision
        // resolution, but must not leak into visible topology or search parity.
        XCTAssertEqual(
            try measurement(.sourceManagedEventMappings, in: result.report).sourceCount,
            fixture.inventory.bindings.count
        )
        XCTAssertEqual(
            try measurement(.visibleRootTopology, in: result.report).sourceCount,
            fixture.inventory.bindings.filter { $0.rootKind != .draftBaseAnchor }.count
        )
        XCTAssertEqual(
            try measurement(.searchResultSets, in: result.report).status,
            .exact
        )

        let evidence = try canonicalEvidenceData(
            report: result.report,
            receipt: receipt
        )
        let contentFreeText = String(decoding: evidence, as: UTF8.self)
        for sensitiveValue in fixture.sensitiveValues {
            XCTAssertFalse(
                contentFreeText.contains(sensitiveValue),
                "Parity evidence leaked source content: \(sensitiveValue)"
            )
        }
        await store.close()
    }

    func testProjectionTamperIsUnexplainedAndCannotIssueReceipt() async throws {
        try await assertTamperFailsClosed(
            label: "projection",
            sql: """
            UPDATE entry_projection
            SET title = 'parity-projection-tampered'
            WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
              AND entry_id = (
                  SELECT entry_id
                  FROM entry_projection
                  WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
                    AND selected_event_hash IS NOT NULL
                  ORDER BY entry_id
                  LIMIT 1
              )
            """,
            expectedDimension: .exactTitleBodyBytes
        )
    }

    func testSearchIndexTamperIsUnexplainedAndCannotIssueReceipt() async throws {
        try await assertTamperFailsClosed(
            label: "fts",
            sql: """
            UPDATE managed_entry_fts
            SET title = 'parity-fts-tampered'
            WHERE rowid = (
                SELECT rowid
                FROM managed_entry_fts
                WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
                ORDER BY entry_id
                LIMIT 1
            )
            """,
            expectedDimension: .searchResultSets
        )
    }

    func testSourceManagedMappingTamperIsUnexplainedAndCannotIssueReceipt() async throws {
        try await assertTamperFailsClosed(
            label: "mapping",
            sql: """
            UPDATE legacy_import_artifacts
            SET managed_event_hash = (
                SELECT event_hash
                FROM event_nodes
                WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
                  AND event_hash != legacy_import_artifacts.managed_event_hash
                ORDER BY event_hash
                LIMIT 1
            )
            WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
              AND source_digest = (
                  SELECT source_digest
                  FROM legacy_import_artifacts
                  WHERE namespace_id = '\(LegacyParityIntegrationFixture.namespaceID)'
                  ORDER BY source_digest
                  LIMIT 1
              )
            """,
            expectedDimension: .sourceManagedEventMappings
        )
    }

    private func assertTamperFailsClosed(
        label: String,
        sql: String,
        expectedDimension: JournalLegacyParityDimension
    ) async throws {
        let fixture = try LegacyParityIntegrationFixture(label: label)
        defer { fixture.remove() }
        let imported = try await fixture.createCommittedStore()
        await imported.close()

        let raw = try LegacyParityIntegrationRawDatabase(url: fixture.databaseURL)
        try raw.execute(sql)
        raw.close()

        let reopened: JournalManagedStore
        do {
            reopened = try await JournalManagedStore.open(at: fixture.databaseURL)
        } catch let error as JournalManagedStoreError {
            // Mapping corruption is part of the managed-store integrity surface,
            // so it is stronger to reject the database before parity evaluation.
            XCTAssertEqual(expectedDimension, .sourceManagedEventMappings)
            XCTAssertEqual(error, .integrityFailure(.legacyImportEvidence))
            return
        }
        let result = try await reopened.evaluateLegacyParity(
            inventory: fixture.inventory,
            sourceFingerprint: fixture.sourceFingerprint,
            frozenSearchCorpus: fixture.searchCorpus,
            managedTargetIntegrityGeneration: 2
        )
        let tamperedStatus = try measurement(
            expectedDimension,
            in: result.report
        ).status
        await reopened.close()

        XCTAssertGreaterThan(result.report.unexplainedMismatchCount, 0)
        XCTAssertEqual(tamperedStatus, .unexplainedMismatch)
        XCTAssertNil(result.receipt, "A mismatched parity scan must not issue a receipt")
    }

    private func measurement(
        _ dimension: JournalLegacyParityDimension,
        in report: JournalLegacyParityReport
    ) throws -> JournalLegacyParityMeasurement {
        try XCTUnwrap(report.measurements.first { $0.dimension == dimension })
    }

    private func canonicalEvidenceData(
        report: JournalLegacyParityReport,
        receipt: JournalLegacyParityScanReceipt
    ) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(
            LegacyParityEvidenceEnvelope(report: report, receipt: receipt)
        )
    }
}

private struct LegacyParityEvidenceEnvelope: Codable {
    let report: JournalLegacyParityReport
    let receipt: JournalLegacyParityScanReceipt
}

private struct LegacyParityIntegrationFixture {
    static let namespaceID = String(repeating: "6", count: 64)

    let rootURL: URL
    let databaseURL: URL
    let namespaceID = Self.namespaceID
    let migrationEpochDigest = String(repeating: "7", count: 64)
    let migrationSeedDigest = String(repeating: "8", count: 64)
    let inventory: JournalLegacyValidatedInventory
    let sourceFingerprint: JournalLegacySourceFingerprint
    let historicalDraft: JournalDraftRecoveryRecord
    let searchCorpus = [
        "visible-token",
        "trash-token",
        "conflict-token",
        "current-token",
        "absent-token",
    ]
    let sensitiveValues: [String]

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-legacy-parity-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")

        let pinnedMedia = MediaRef(
            schemaVersion: 3,
            globalKey: "parity-global-pinned",
            localIdentifier: "parity-local-pinned-secret",
            originDeviceID: "parity-device-secret",
            mediaType: .photo,
            filename: "parity-pinned-secret.jpg",
            pixelWidth: 1_920,
            pixelHeight: 1_080
        )
        let hiddenMedia = MediaRef(
            schemaVersion: 3,
            globalKey: "parity-global-hidden",
            localIdentifier: "parity-local-hidden-secret",
            originDeviceID: "parity-device-secret",
            mediaType: .video,
            filename: "parity-hidden-secret.mov",
            pixelWidth: 1_080,
            pixelHeight: 1_920
        )

        let visible = try Self.makeVersionedPair(
            index: 1,
            title: "Visible Secret Title",
            body: "visible-token Visible Secret Body",
            isStarred: true,
            pinnedMedia: [pinnedMedia],
            hiddenMedia: [hiddenMedia],
            mediaRefs: [pinnedMedia, hiddenMedia]
        )
        let trash = try Self.makeVersionedPair(
            index: 2,
            title: "Trash Secret Title",
            body: "trash-token Trash Secret Body",
            isTrashed: true
        )

        let conflictEntryID = Self.fixedEntryID(3)
        let conflictFirstPair = try Self.makeVersionedPair(
            index: 3,
            entryID: conflictEntryID,
            title: "Conflict First Secret Title",
            body: "conflict-token Conflict First Secret Body"
        )
        let conflictSecondPair = try Self.makeVersionedPair(
            index: 4,
            entryID: conflictEntryID,
            title: "Conflict Second Secret Title",
            body: "conflict-token Conflict Second Secret Body"
        )
        let conflictFirst = try Self.makeProjectedSnapshot(
            pair: conflictFirstPair,
            eventIndex: 3,
            parents: []
        )
        let conflictSecond = try Self.makeProjectedSnapshot(
            pair: conflictSecondPair,
            eventIndex: 4,
            parents: []
        )

        let tombstone = try Self.makeTombstone(index: 5)

        let rootPair = try Self.makeVersionedPair(
            index: 6,
            title: "Anchor Root Secret Title",
            body: "anchor-token Anchor Root Secret Body"
        )
        let rootEvent = try Self.makeProjectedSnapshot(
            pair: rootPair,
            eventIndex: 6,
            parents: []
        )
        let currentPair = try Self.makeVersionedPair(
            index: 7,
            entryID: rootPair.entry.id,
            title: "Current Secret Title",
            body: "current-token Current Secret Body"
        )
        let currentEvent = try Self.makeProjectedSnapshot(
            pair: currentPair,
            eventIndex: 7,
            parents: [rootEvent.selfHash]
        )

        let draft = JournalDraftRecoveryRecord(
            rootID: JournalRootID(identityMaterial: "parity-fixture-root"),
            editorInstanceID: Self.fixedUUID(700),
            generation: 1,
            entryID: rootPair.entry.id,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "Draft Secret Title",
            body: "draft-token Draft Secret Body",
            baseRevision: rootPair.entry.revision,
            updatedAt: Date(timeIntervalSince1970: 1_750_200_700)
        )
        historicalDraft = draft

        inventory = try Self.freeze(
            events: [
                conflictFirst,
                conflictSecond,
                tombstone,
                rootEvent,
                currentEvent,
            ],
            pairs: [
                visible.candidate,
                trash.candidate,
                conflictFirstPair.candidate,
                currentPair.candidate,
            ],
            drafts: [.editorRecovery(draft)]
        )
        sourceFingerprint = try JournalLegacySourceFingerprint(
            regularFileCount: inventory.importerArtifacts.count,
            directoryCount: 4,
            totalByteCount: Int64(
                inventory.importerArtifacts.reduce(0) {
                    $0 + $1.canonicalLegacyEventBytes.count
                        + ($1.canonicalSidecarBytes?.count ?? 0)
                }
            ),
            canonicalListingDigest: inventory.sourceFingerprint,
            sourcePairSetDigest: String(repeating: "a", count: 64),
            metadataDigest: String(repeating: "b", count: 64)
        )

        sensitiveValues = [
            visible.sidecar.title,
            visible.body,
            trash.sidecar.title,
            trash.body,
            conflictFirstPair.sidecar.title,
            conflictFirstPair.body,
            conflictSecondPair.sidecar.title,
            conflictSecondPair.body,
            rootPair.sidecar.title,
            rootPair.body,
            currentPair.sidecar.title,
            currentPair.body,
            draft.title,
            draft.body,
            "parity-local-pinned-secret",
            "parity-local-hidden-secret",
            "parity-global-pinned",
            "parity-global-hidden",
            "parity-device-secret",
            "parity-pinned-secret.jpg",
            "parity-hidden-secret.mov",
            Self.relativePath(visible.entry.locator, "md"),
            Self.relativePath(visible.entry.locator, "json"),
        ]
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func createCommittedStore() async throws -> JournalManagedStore {
        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: inventory.importerArtifacts,
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-parity-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: inventory.importerArtifacts,
            ledger: nil,
            maximumArtifactCount: inventory.importerArtifacts.count
        )
        guard result.ledger.isComplete else {
            throw LegacyParityFixtureError.incompleteImport
        }

        let anchorDraft = try XCTUnwrap(
            inventory.drafts.first { $0.baseDisposition == .draftBaseAnchor }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let canonicalDraft = try encoder.encode(historicalDraft)
        let draftGeneration = JournalManagedLegacyDraftGeneration(
            kind: .editorRecovery,
            canonicalPayload: canonicalDraft,
            baseDisposition: .draftBaseAnchor,
            baseSourceDigest: try XCTUnwrap(anchorDraft.baseSourceDigest),
            createdAtMilliseconds: 1_750_200_700_000,
            updatedAtMilliseconds: 1_750_200_700_000
        )

        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "parity-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_200_000_000
            )
        )
        _ = try await store.applyLegacyImportBatch(
            JournalManagedLegacyImportBatch(
                journalNamespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                validatedInventorySourceFingerprint:
                    inventory.sourceFingerprint,
                importHandoff: handoff,
                result: result,
                observedAtMilliseconds: 1_750_200_800_000,
                draftGenerations: [draftGeneration]
            )
        )
        _ = try await store.verifyIntegrity()
        return store
    }

    private static func freeze(
        events: [JournalEntryBranchEvent],
        pairs: [JournalLegacyRawExactPairCandidate],
        drafts: [JournalLegacyRawDraftEvidence]
    ) throws -> JournalLegacyValidatedInventory {
        try JournalLegacyValidatedInventory.freeze(
            branchEvents: try events.map {
                JournalLegacyRawBranchEventEvidence(
                    event: $0,
                    canonicalBytes: try $0.canonicalJSONData()
                )
            },
            exactPairCandidates: pairs,
            quarantineEvidence: [],
            drafts: drafts,
            canonicalDivergences: []
        )
    }

    private static func makeVersionedPair(
        index: Int,
        entryID: EntryID? = nil,
        title: String,
        body: String,
        isStarred: Bool = false,
        isTrashed: Bool = false,
        pinnedMedia: [MediaRef] = [],
        hiddenMedia: [MediaRef] = [],
        mediaRefs: [MediaRef] = []
    ) throws -> LegacyParityPairFixture {
        let entryID = entryID ?? fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let persisted = PersistedRevision(
            sequence: UInt64(index + 1),
            writerID: "parity-fixture-writer",
            operationID: fixedUUID(index + 100),
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        let sidecar = JournalSidecar(
            schemaVersion: 3,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: title,
            isStarred: isStarred,
            pinnedMedia: pinnedMedia,
            hiddenMedia: hiddenMedia,
            mediaRefs: mediaRefs,
            isTrashed: isTrashed,
            updatedAt: Date(timeIntervalSince1970: 1_750_200_000 + Double(index)),
            logicalEntryID: entryID,
            revision: persisted,
            markdownBodyDigest: persisted.observedDigest
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let markdownBytes = try JournalMarkdownCodec.encode(
            body: body,
            entryID: entryID,
            revision: persisted
        )
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: persisted,
            observedDigest: pairDigest(markdownBytes, sidecarBytes)
        )
        return LegacyParityPairFixture(
            entry: VersionedEntry(
                id: entryID,
                entry: JournalEntry(
                    date: try XCTUnwrap(DateFormatting.day(from: locator.dateString)),
                    body: body,
                    sidecar: sidecar,
                    entryID: locator.storageBasename
                ),
                revision: revision,
                locator: locator
            ),
            sidecar: sidecar,
            body: body,
            markdownBytes: markdownBytes,
            sidecarBytes: sidecarBytes
        )
    }

    private static func makeProjectedSnapshot(
        pair: LegacyParityPairFixture,
        eventIndex: Int,
        parents: [String]
    ) throws -> JournalEntryBranchEvent {
        let content = try JournalEntryBranchContent(
            versionedEntry: pair.entry,
            canonicalSidecarJSON: pair.sidecarBytes
        )
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: relativePath(pair.entry.locator, "json"),
                    newData: pair.sidecarBytes
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: relativePath(pair.entry.locator, "md"),
                    newData: pair.markdownBytes
                ),
            ]
        )
        return try JournalEntryBranchEvent.snapshot(
            operationID: fixedUUID(eventIndex + 300),
            semanticCommandDigest: String(repeating: "8", count: 64),
            entryID: pair.entry.id,
            parentEventHashes: parents,
            authorizationLineage: JournalWriterCapabilityLineage(
                lineageID: String(repeating: "6", count: 64),
                headEventHash: String(repeating: "7", count: 64),
                generation: 1
            ),
            writerAcknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: String(repeating: "5", count: 64),
                appBuild: 76,
                protocolVersion: .branchSnapshotV4
            ),
            projection: projection,
            content: content
        )
    }

    private static func makeTombstone(index: Int) throws -> JournalEntryBranchEvent {
        let entryID = fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: relativePath(locator, "json"),
                    newData: nil
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: relativePath(locator, "md"),
                    newData: nil
                ),
            ]
        )
        return try JournalEntryBranchEvent.tombstone(
            operationID: fixedUUID(index + 500),
            semanticCommandDigest: String(repeating: "4", count: 64),
            entryID: entryID,
            parentEventHashes: [],
            authorizationLineage: JournalWriterCapabilityLineage(
                lineageID: String(repeating: "3", count: 64),
                headEventHash: String(repeating: "2", count: 64),
                generation: 1
            ),
            writerAcknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: String(repeating: "1", count: 64),
                appBuild: 76,
                protocolVersion: .branchSnapshotV4
            ),
            projection: projection,
            deletedLocators: [locator]
        )
    }

    private static func relativePath(_ locator: StorageLocator, _ ext: String) -> String {
        let parts = locator.dateString.split(separator: "-")
        return "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(ext)"
    }

    private static func pairDigest(_ markdown: Data, _ sidecar: Data) -> String {
        var material = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &material)
        material.append(markdown)
        appendLength(sidecar.count, to: &material)
        material.append(sidecar)
        return JournalMarkdownCodec.bodyDigest(for: material)
    }

    private static func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private static func fixedEntryID(_ value: Int) -> EntryID {
        EntryID(rawValue: fixedUUID(value))
    }

    private static func fixedUUID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "82000000-0000-4000-8000-%012d", value))!
    }
}

private struct LegacyParityPairFixture {
    let entry: VersionedEntry
    let sidecar: JournalSidecar
    let body: String
    let markdownBytes: Data
    let sidecarBytes: Data

    var candidate: JournalLegacyRawExactPairCandidate {
        JournalLegacyRawExactPairCandidate(
            locator: entry.locator,
            markdownBytes: markdownBytes,
            sidecarBytes: sidecarBytes
        )
    }
}

private enum LegacyParityFixtureError: Error {
    case incompleteImport
}

private final class LegacyParityIntegrationRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              database != nil else {
            throw LegacyParityRawDatabaseError.open
        }
    }

    func execute(_ sql: String) throws {
        guard let database else { throw LegacyParityRawDatabaseError.closed }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(database, sql, nil, nil, &errorMessage)
        defer { sqlite3_free(errorMessage) }
        guard result == SQLITE_OK else {
            throw LegacyParityRawDatabaseError.execute(
                errorMessage.map { String(cString: $0) } ?? "sqlite error \(result)"
            )
        }
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }
}

private enum LegacyParityRawDatabaseError: Error {
    case open
    case closed
    case execute(String)
}
