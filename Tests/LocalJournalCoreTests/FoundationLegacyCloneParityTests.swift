import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

#if os(macOS)
final class FoundationLegacyCloneParityTests: XCTestCase {
    func testSealedTaskOwnedCloneImportsRestartablyToExplainedParityFixedPoint() async throws {
        XCTAssertEqual(
            JournalManagedReadShadow.productionAuthority,
            .fileJournalRepository
        )
        XCTAssertFalse(JournalManagedReadShadow.allowsManagedWrites)

        let fixture = try LegacyCloneParityFixture()
        let sourceInitial = try fixture.treeFingerprint(fixture.sourceURL)
        try fixture.clone(expectedFingerprint: sourceInitial.rawValue)
        let sourceAfterClone = try fixture.treeFingerprint(fixture.sourceURL)
        let cloneBeforeSeal = try fixture.treeFingerprint(fixture.cloneURL)
        XCTAssertEqual(sourceAfterClone, sourceInitial)
        XCTAssertEqual(cloneBeforeSeal, sourceInitial)

        try fixture.sealClone()
        let sealedCloneInitial = try fixture.treeFingerprint(fixture.cloneURL)
        let cloneEvidence = try fixture.loadEvidenceFromClone()
        let inventory = try JournalLegacyValidatedInventory.freeze(
            branchEvents: cloneEvidence.branchEvents,
            exactPairCandidates: cloneEvidence.pairs,
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )

        XCTAssertEqual(inventory.importerArtifacts.count, 3)
        XCTAssertEqual(inventory.bindings.count, 3)
        XCTAssertEqual(
            Set(inventory.bindings.map(\.rootKind)),
            [.visible, .trash, .tombstone]
        )
        XCTAssertEqual(
            Set(inventory.bindings.map(\.entryID)).count,
            inventory.bindings.count
        )

        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: inventory.importerArtifacts,
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            migrationSeedDigest: fixture.migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        let canonicalHandoff = try handoff.canonicalJSONData()
        XCTAssertEqual(
            try JournalLegacyShadowImportHandoff.decodeCanonicalJSONData(
                canonicalHandoff
            ),
            handoff
        )

        let importer = JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-clone-parity"
        )
        var ledger: JournalLegacyShadowImportLedger?
        var importedEvents: [JournalManagedEventV1] = []
        var batchCount = 0
        var store = try await JournalManagedStore.create(
            at: fixture.databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: fixture.namespaceID,
                localStoreID: "clone-parity-\(UUID().uuidString)",
                migrationEpoch: fixture.migrationEpochDigest,
                createdAtMilliseconds: 1_750_300_000_000
            )
        )

        repeat {
            let planned = try importer.importBatch(
                handoff: handoff,
                artifacts: inventory.importerArtifacts,
                ledger: ledger,
                maximumArtifactCount: 1
            )
            XCTAssertEqual(
                planned.parityReport.isComplete,
                planned.ledger.isComplete
            )
            XCTAssertEqual(
                planned.parityReport.mappedArtifactCount,
                planned.ledger.importedArtifactCount
            )
            XCTAssertLessThanOrEqual(planned.importedEvents.count, 1)
            importedEvents.append(contentsOf: planned.importedEvents)
            batchCount += 1
            let outcome = try await store.applyLegacyImportBatch(
                JournalManagedLegacyImportBatch(
                    journalNamespaceID: fixture.namespaceID,
                    migrationEpochDigest: fixture.migrationEpochDigest,
                    validatedInventorySourceFingerprint:
                        inventory.sourceFingerprint,
                    importHandoff: handoff,
                    result: planned,
                    observedAtMilliseconds:
                        1_750_300_000_000 + Int64(planned.ledger.nextCursor),
                    deviceMediaBindings: []
                )
            )
            XCTAssertEqual(outcome, .committed(searchIndexed: true))
            ledger = planned.ledger
            _ = try await store.verifyIntegrity()
            if !planned.ledger.isComplete {
                await store.close()
                store = try await JournalManagedStore.open(at: fixture.databaseURL)
            }
        } while ledger?.isComplete != true

        let finalLedger = try XCTUnwrap(ledger)
        XCTAssertEqual(batchCount, inventory.importerArtifacts.count)
        XCTAssertTrue(finalLedger.isComplete)
        XCTAssertEqual(
            finalLedger.importedArtifactCount,
            inventory.importerArtifacts.count
        )
        let durableLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertEqual(durableLedger, finalLedger)

        let repeated = try importer.importBatch(
            handoff: handoff,
            artifacts: inventory.importerArtifacts,
            ledger: finalLedger,
            maximumArtifactCount: 1
        )
        XCTAssertTrue(repeated.importedEvents.isEmpty)
        XCTAssertEqual(repeated.ledger, finalLedger)
        let repeatedOutcome = try await store.applyLegacyImportBatch(
            JournalManagedLegacyImportBatch(
                journalNamespaceID: fixture.namespaceID,
                migrationEpochDigest: fixture.migrationEpochDigest,
                validatedInventorySourceFingerprint: inventory.sourceFingerprint,
                importHandoff: handoff,
                result: repeated,
                observedAtMilliseconds: 1_750_300_100_000,
                deviceMediaBindings: []
            )
        )
        XCTAssertEqual(repeatedOutcome, .alreadyCommitted(searchIndexed: true))

        let sourceFingerprint = try JournalLegacySourceFingerprint(
            regularFileCount: sourceInitial.regularFileCount,
            directoryCount: sourceInitial.directoryCount,
            totalByteCount: sourceInitial.totalByteCount,
            canonicalListingDigest: inventory.sourceFingerprint,
            sourcePairSetDigest: fixture.digest(
                domain: "LocalJournal.CloneParity.PairSet.v1",
                chunks: cloneEvidence.pairBytes
            ),
            metadataDigest: fixture.digest(
                domain: "LocalJournal.CloneParity.BranchSet.v1",
                chunks: cloneEvidence.branchBytes
            )
        )
        let parity = try await store.evaluateLegacyParity(
            inventory: inventory,
            sourceFingerprint: sourceFingerprint,
            frozenSearchCorpus: [
                "clone-active-token",
                "clone-trash-token",
                "clone-absent-token",
            ],
            managedTargetIntegrityGeneration: 1
        )
        XCTAssertEqual(
            Set(parity.report.measurements.map(\.dimension)),
            Set(JournalLegacyParityDimension.allCases)
        )
        XCTAssertEqual(parity.report.unexplainedMismatchCount, 0)
        XCTAssertEqual(
            parity.report.measurements.filter {
                $0.status == .unexplainedMismatch
            }.count,
            0
        )
        let receipt = try XCTUnwrap(parity.receipt)
        XCTAssertEqual(receipt.reportDigest, parity.report.reportDigest)
        XCTAssertEqual(
            receipt.sourceFingerprintDigest,
            sourceFingerprint.fingerprintDigest
        )

        let snapshots = importedEvents.compactMap { event -> JournalManagedSnapshotV1? in
            guard case .snapshot(let snapshot) = event.payload else { return nil }
            return snapshot
        }
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertEqual(Set(snapshots.map(\.journalDay)), ["2026-07-22"])
        XCTAssertEqual(
            snapshots.reduce(0) { $0 + $1.portableMediaReferences.count },
            1
        )
        let managedCanonicalBytes = try importedEvents.map {
            try $0.canonicalJSONData()
        }
        for excluded in fixture.deviceLocalMediaSecrets {
            XCTAssertTrue(
                cloneEvidence.pairBytes.contains { $0.contains(Data(excluded.utf8)) },
                "The task-owned source fixture must actually contain \(excluded)"
            )
            XCTAssertFalse(
                managedCanonicalBytes.contains { $0.contains(Data(excluded.utf8)) },
                "Managed canonical events retained device-local media evidence"
            )
        }

        await store.close()
        let database = try LegacyCloneParityReadOnlyDatabase(
            url: fixture.databaseURL
        )
        XCTAssertEqual(
            try database.integer("SELECT COUNT(*) FROM device_media_bindings"),
            0
        )
        database.close()

        let sourceFinal = try fixture.treeFingerprint(fixture.sourceURL)
        let sealedCloneFinal = try fixture.treeFingerprint(fixture.cloneURL)
        XCTAssertEqual(sourceFinal, sourceInitial)
        XCTAssertEqual(sealedCloneFinal, sealedCloneInitial)
        XCTAssertEqual(
            JournalManagedReadShadow.productionAuthority,
            .fileJournalRepository
        )
        XCTAssertFalse(JournalManagedReadShadow.allowsManagedWrites)

        let evidenceURL = try fixture.writeEvidence(
            sourceInitial: sourceInitial,
            sourceFinal: sourceFinal,
            cloneBeforeSeal: cloneBeforeSeal,
            sealedCloneInitial: sealedCloneInitial,
            sealedCloneFinal: sealedCloneFinal,
            inventory: inventory,
            handoff: handoff,
            ledger: finalLedger,
            parity: parity,
            receipt: receipt,
            batchCount: batchCount
        )
        print(
            "PHASE3_CLONE_PARITY_EVIDENCE path=\(evidenceURL.path) "
                + "artifacts=\(inventory.importerArtifacts.count) "
                + "batches=\(batchCount) "
                + "parity_dimensions=\(parity.report.measurements.count) "
                + "unexplained=\(parity.report.unexplainedMismatchCount) "
                + "device_bindings=0 authority=fileJournalRepository"
        )
    }
}

private struct LegacyCloneParityFixture {
    let runRootURL: URL
    let sourceURL: URL
    let cloneURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "1", count: 64)
    let migrationEpochDigest = String(repeating: "2", count: 64)
    let migrationSeedDigest = String(repeating: "3", count: 64)
    let deviceLocalMediaSecrets = [
        "clone-local-photo-secret",
        "clone-device-secret",
        "clone-private-filename.jpg",
    ]

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        let requestedRoot: URL
        if let explicitRoot = environment["LOCALJOURNAL_PHASE3_EVIDENCE_ROOT"] {
            requestedRoot = URL(fileURLWithPath: explicitRoot, isDirectory: true)
        } else {
            requestedRoot = FileManager.default.temporaryDirectory.appendingPathComponent(
                "LocalJournalPhase3CloneParityEvidence",
                isDirectory: true
            )
        }
        let standardizedEvidencePath = requestedRoot.standardizedFileURL.path
        let physicalEvidencePath: String
        if standardizedEvidencePath == "/var"
            || standardizedEvidencePath.hasPrefix("/var/")
            || standardizedEvidencePath == "/tmp"
            || standardizedEvidencePath.hasPrefix("/tmp/") {
            physicalEvidencePath = "/private" + standardizedEvidencePath
        } else {
            physicalEvidencePath = standardizedEvidencePath
        }
        let evidenceRoot = URL(
            fileURLWithPath: physicalEvidencePath,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: evidenceRoot,
            withIntermediateDirectories: true
        )
        runRootURL = evidenceRoot.appendingPathComponent(
            "clone-parity-\(UUID().uuidString)",
            isDirectory: true
        )
        sourceURL = runRootURL.appendingPathComponent(
            "task-owned-legacy-source",
            isDirectory: true
        )
        cloneURL = runRootURL.appendingPathComponent(
            "sealed-read-only-clone",
            isDirectory: true
        )
        databaseURL = runRootURL.appendingPathComponent("managed.sqlite")
        try FileManager.default.createDirectory(
            at: sourceURL,
            withIntermediateDirectories: true
        )
        try createTaskOwnedSource()
    }

    func treeFingerprint(_ root: URL) throws -> LegacyCloneTreeFingerprint {
        let raw = try shellFunction(
            "localjournal_tree_fingerprint",
            arguments: [root.path]
        )
        return try LegacyCloneTreeFingerprint(rawValue: raw)
    }

    func clone(expectedFingerprint: String) throws {
        _ = try shellFunction(
            "localjournal_clone_from_read_only_source",
            arguments: [sourceURL.path, cloneURL.path, expectedFingerprint]
        )
    }

    func sealClone() throws {
        _ = try runExecutable(
            "/bin/chmod",
            arguments: ["-R", "a-w", cloneURL.path]
        )
    }

    func loadEvidenceFromClone() throws -> LegacyCloneLoadedEvidence {
        let entries = cloneURL.appendingPathComponent(
            "entries/2026/07",
            isDirectory: true
        )
        let sidecarURLs = try FileManager.default.contentsOfDirectory(
            at: entries,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
        var pairs: [JournalLegacyRawExactPairCandidate] = []
        var pairBytes: [Data] = []
        let sidecarDecoder = JSONDecoder()
        sidecarDecoder.dateDecodingStrategy = .iso8601
        for sidecarURL in sidecarURLs {
            let sidecarBytes = try Data(contentsOf: sidecarURL)
            let sidecar = try sidecarDecoder.decode(
                JournalSidecar.self,
                from: sidecarBytes
            )
            guard let entryID = sidecar.logicalEntryID else {
                throw LegacyCloneParityFixtureError.missingLogicalEntryID
            }
            let locator = try StorageLocator.current(
                entryID: entryID,
                dateString: sidecar.date
            )
            guard locator.storageBasename
                    == sidecarURL.deletingPathExtension().lastPathComponent else {
                throw LegacyCloneParityFixtureError.locatorMismatch
            }
            let markdownURL = sidecarURL.deletingPathExtension()
                .appendingPathExtension("md")
            let markdownBytes = try Data(contentsOf: markdownURL)
            pairs.append(
                JournalLegacyRawExactPairCandidate(
                    locator: locator,
                    markdownBytes: markdownBytes,
                    sidecarBytes: sidecarBytes
                )
            )
            pairBytes.append(markdownBytes)
            pairBytes.append(sidecarBytes)
        }

        let branches = cloneURL.appendingPathComponent(
            "branch-events",
            isDirectory: true
        )
        let branchURLs = try FileManager.default.contentsOfDirectory(
            at: branches,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }.sorted {
            $0.lastPathComponent < $1.lastPathComponent
        }
        let branchDecoder = JSONDecoder()
        branchDecoder.dateDecodingStrategy = .deferredToDate
        var branchEvents: [JournalLegacyRawBranchEventEvidence] = []
        var branchBytes: [Data] = []
        for branchURL in branchURLs {
            let canonicalBytes = try Data(contentsOf: branchURL)
            let event = try branchDecoder.decode(
                JournalEntryBranchEvent.self,
                from: canonicalBytes
            )
            try event.validate()
            guard try event.canonicalJSONData() == canonicalBytes,
                  event.selfHash
                    == branchURL.deletingPathExtension().lastPathComponent else {
                throw LegacyCloneParityFixtureError.nonCanonicalBranchEvidence
            }
            branchEvents.append(
                JournalLegacyRawBranchEventEvidence(
                    event: event,
                    canonicalBytes: canonicalBytes
                )
            )
            branchBytes.append(canonicalBytes)
        }
        return LegacyCloneLoadedEvidence(
            pairs: pairs,
            pairBytes: pairBytes,
            branchEvents: branchEvents,
            branchBytes: branchBytes
        )
    }

    func digest(domain: String, chunks: [Data]) -> String {
        var material = Data(domain.utf8)
        material.append(0)
        for chunk in chunks {
            var length = UInt64(chunk.count).bigEndian
            withUnsafeBytes(of: &length) { material.append(contentsOf: $0) }
            material.append(chunk)
        }
        return SHA256.hash(data: material)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    func writeEvidence(
        sourceInitial: LegacyCloneTreeFingerprint,
        sourceFinal: LegacyCloneTreeFingerprint,
        cloneBeforeSeal: LegacyCloneTreeFingerprint,
        sealedCloneInitial: LegacyCloneTreeFingerprint,
        sealedCloneFinal: LegacyCloneTreeFingerprint,
        inventory: JournalLegacyValidatedInventory,
        handoff: JournalLegacyShadowImportHandoff,
        ledger: JournalLegacyShadowImportLedger,
        parity: JournalLegacyParityIntegrationResult,
        receipt: JournalLegacyParityScanReceipt,
        batchCount: Int
    ) throws -> URL {
        let statusCounts = Dictionary(
            grouping: parity.report.measurements.map { String(describing: $0.status) },
            by: { $0 }
        ).mapValues(\.count)
        let evidence = [
            "kind=task-owned-synthetic-clone-parity",
            "source_initial=\(sourceInitial.rawValue)",
            "source_final=\(sourceFinal.rawValue)",
            "clone_before_seal=\(cloneBeforeSeal.rawValue)",
            "sealed_clone_initial=\(sealedCloneInitial.rawValue)",
            "sealed_clone_final=\(sealedCloneFinal.rawValue)",
            "source_unchanged=\(sourceInitial == sourceFinal)",
            "sealed_clone_unchanged=\(sealedCloneInitial == sealedCloneFinal)",
            "inventory_fingerprint=\(inventory.sourceFingerprint)",
            "handoff_fingerprint=\(handoff.sourceFingerprint)",
            "handoff_manifest=\(handoff.context.migrationManifestDigest)",
            "ledger_complete=\(ledger.isComplete)",
            "ledger_imported=\(ledger.importedArtifactCount)",
            "batch_count=\(batchCount)",
            "parity_dimensions=\(parity.report.measurements.count)",
            "parity_unexplained=\(parity.report.unexplainedMismatchCount)",
            "parity_status_counts=\(statusCounts)",
            "parity_report_digest=\(parity.report.reportDigest)",
            "receipt_source_fingerprint_digest=\(receipt.sourceFingerprintDigest)",
            "receipt_generation=\(receipt.managedTargetIntegrityGeneration)",
            "portable_media_count=1",
            "device_media_binding_count=0",
            "production_authority=fileJournalRepository",
            "managed_writes_allowed=false",
            "personal_data_touched=false",
            "cloudkit_touched=false",
            "",
        ].joined(separator: "\n")
        let url = runRootURL.appendingPathComponent("clone-parity-evidence.txt")
        try Data(evidence.utf8).write(to: url, options: .atomic)
        return url
    }

    private func createTaskOwnedSource() throws {
        let entries = sourceURL.appendingPathComponent(
            "entries/2026/07",
            isDirectory: true
        )
        let branches = sourceURL.appendingPathComponent(
            "branch-events",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: entries,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: branches,
            withIntermediateDirectories: true
        )

        let media = MediaRef(
            schemaVersion: 3,
            globalKey: "clone-portable-global",
            localIdentifier: deviceLocalMediaSecrets[0],
            originDeviceID: deviceLocalMediaSecrets[1],
            creationDate: Date(timeIntervalSince1970: 1_750_300_001),
            mediaType: .photo,
            filename: deviceLocalMediaSecrets[2],
            pixelWidth: 1_200,
            pixelHeight: 800
        )
        let active = try makePair(
            index: 1,
            title: "Clone Active",
            body: "clone-active-token active body",
            isTrashed: false,
            media: [media]
        )
        let trash = try makePair(
            index: 2,
            title: "Clone Trash",
            body: "clone-trash-token trash body",
            isTrashed: true,
            media: []
        )
        let activeEvent = try makeSnapshotEvent(pair: active, index: 1)
        let trashEvent = try makeSnapshotEvent(pair: trash, index: 2)
        let tombstoneEvent = try makeTombstoneEvent(index: 3)

        for pair in [active, trash] {
            try pair.markdownBytes.write(
                to: entries.appendingPathComponent(
                    "\(pair.entry.locator.storageBasename).md"
                )
            )
            try pair.sidecarBytes.write(
                to: entries.appendingPathComponent(
                    "\(pair.entry.locator.storageBasename).json"
                )
            )
        }
        for event in [activeEvent, trashEvent, tombstoneEvent] {
            try event.canonicalJSONData().write(
                to: branches.appendingPathComponent("\(event.selfHash).json")
            )
        }
    }

    private func makePair(
        index: Int,
        title: String,
        body: String,
        isTrashed: Bool,
        media: [MediaRef]
    ) throws -> LegacyClonePair {
        let entryID = EntryID(rawValue: fixedUUID(index))
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let persisted = PersistedRevision(
            sequence: UInt64(index),
            writerID: "task-owned-clone-writer",
            operationID: fixedUUID(index + 100),
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        let sidecar = JournalSidecar(
            schemaVersion: 3,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: title,
            isStarred: index == 1,
            pinnedMedia: media,
            mediaRefs: media,
            isTrashed: isTrashed,
            lastEditedDevice: "task-owned-clone-device",
            updatedAt: Date(timeIntervalSince1970: 1_750_300_000 + Double(index)),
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
        let entry = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try requiredDay(locator.dateString),
                body: body,
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
        return LegacyClonePair(
            entry: entry,
            markdownBytes: markdownBytes,
            sidecarBytes: sidecarBytes
        )
    }

    private func makeSnapshotEvent(
        pair: LegacyClonePair,
        index: Int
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
            operationID: fixedUUID(index + 200),
            semanticCommandDigest: String(repeating: "4", count: 64),
            entryID: pair.entry.id,
            parentEventHashes: [],
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            projection: projection,
            content: content
        )
    }

    private func makeTombstoneEvent(index: Int) throws -> JournalEntryBranchEvent {
        let entryID = EntryID(rawValue: fixedUUID(index))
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
            operationID: fixedUUID(index + 200),
            semanticCommandDigest: String(repeating: "5", count: 64),
            entryID: entryID,
            parentEventHashes: [],
            authorizationLineage: lineage,
            writerAcknowledgement: acknowledgement,
            projection: projection,
            deletedLocators: [locator]
        )
    }

    private var lineage: JournalWriterCapabilityLineage {
        JournalWriterCapabilityLineage(
            lineageID: String(repeating: "6", count: 64),
            headEventHash: String(repeating: "7", count: 64),
            generation: 1
        )
    }

    private var acknowledgement: JournalWriterDeviceAcknowledgement {
        JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: String(repeating: "8", count: 64),
            appBuild: 76,
            protocolVersion: .branchSnapshotV4
        )
    }

    private func relativePath(_ locator: StorageLocator, _ ext: String) -> String {
        let parts = locator.dateString.split(separator: "-")
        return "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(ext)"
    }

    private func pairDigest(_ markdown: Data, _ sidecar: Data) -> String {
        var material = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &material)
        material.append(markdown)
        appendLength(sidecar.count, to: &material)
        material.append(sidecar)
        return JournalMarkdownCodec.bodyDigest(for: material)
    }

    private func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private func fixedUUID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "83000000-0000-4000-8000-%012d",
                value
            )
        )!
    }

    private func requiredDay(_ value: String) throws -> Date {
        guard let day = DateFormatting.day(from: value) else {
            throw LegacyCloneParityFixtureError.invalidDay
        }
        return day
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func shellFunction(
        _ name: String,
        arguments: [String]
    ) throws -> String {
        try runExecutable(
            "/bin/bash",
            arguments: [
                "-c",
                "set -euo pipefail; source \"$1\"; shift; \"$0\" \"$@\"",
                name,
                repositoryRoot.appendingPathComponent(
                    "scripts/lib/read-only-clone.sh"
                ).path,
            ] + arguments
        )
    }

    @discardableResult
    private func runExecutable(
        _ path: String,
        arguments: [String]
    ) throws -> String {
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "FoundationLegacyCloneParityTests.Process",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        String(decoding: stderr, as: UTF8.self),
                ]
            )
        }
        return String(decoding: stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
#endif

private struct LegacyCloneLoadedEvidence {
    let pairs: [JournalLegacyRawExactPairCandidate]
    let pairBytes: [Data]
    let branchEvents: [JournalLegacyRawBranchEventEvidence]
    let branchBytes: [Data]
}

private struct LegacyClonePair {
    let entry: VersionedEntry
    let markdownBytes: Data
    let sidecarBytes: Data
}

private struct LegacyCloneTreeFingerprint: Equatable {
    let rawValue: String
    let digest: String
    let directoryCount: Int
    let regularFileCount: Int
    let totalByteCount: Int64

    init(rawValue: String) throws {
        let fields = rawValue.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 4,
              fields[0].count == 64,
              let directoryCount = Int(fields[1]),
              let regularFileCount = Int(fields[2]),
              let totalByteCount = Int64(fields[3]) else {
            throw LegacyCloneParityFixtureError.invalidFingerprint
        }
        self.rawValue = rawValue
        digest = String(fields[0])
        self.directoryCount = directoryCount
        self.regularFileCount = regularFileCount
        self.totalByteCount = totalByteCount
    }
}

private final class LegacyCloneParityReadOnlyDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READONLY,
            nil
        ) == SQLITE_OK, database != nil else {
            throw LegacyCloneParityFixtureError.databaseOpen
        }
    }

    func integer(_ sql: String) throws -> Int {
        guard let database else {
            throw LegacyCloneParityFixtureError.databaseClosed
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw LegacyCloneParityFixtureError.databaseQuery
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw LegacyCloneParityFixtureError.databaseQuery
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }
}

private enum LegacyCloneParityFixtureError: Error {
    case invalidFingerprint
    case missingLogicalEntryID
    case locatorMismatch
    case nonCanonicalBranchEvidence
    case invalidDay
    case databaseOpen
    case databaseClosed
    case databaseQuery
}
