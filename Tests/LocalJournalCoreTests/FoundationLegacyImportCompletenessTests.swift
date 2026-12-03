import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyImportCompletenessTests: XCTestCase {
    func testBatchWithoutValidatedInventoryFingerprintAndHandoffCannotComplete() async throws {
        let fixture = try CompletenessFixture(label: "missing-binding")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 1)
        let store = try await fixture.createStore()

        let unbound = JournalManagedLegacyImportBatch(
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            result: prepared.result,
            observedAtMilliseconds: 1_750_200_001
        )
        do {
            _ = try await store.applyLegacyImportBatch(unbound)
            XCTFail("Completion must require validated inventory and handoff binding")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        let missingLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertNil(missingLedger)
        await store.close()
    }

    func testHandoffLedgerMismatchIsRejectedBeforeFirstCommit() async throws {
        let fixture = try CompletenessFixture(label: "handoff-mismatch")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 2)
        let wrongHandoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: prepared.inventory.importerArtifacts,
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            migrationSeedDigest: String(repeating: "4", count: 64),
            sourceProtocolVersion: 4
        )
        XCTAssertNotEqual(
            wrongHandoff.context.migrationManifestDigest,
            prepared.result.ledger.migrationManifestDigest
        )
        let batch = JournalManagedLegacyImportBatch(
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            validatedInventorySourceFingerprint:
                prepared.inventory.sourceFingerprint,
            importHandoff: wrongHandoff,
            result: prepared.result,
            observedAtMilliseconds: 1_750_200_002
        )
        let store = try await fixture.createStore()

        do {
            _ = try await store.applyLegacyImportBatch(batch)
            XCTFail("Mismatched handoff and ledger must not commit")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        let missingLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertNil(missingLedger)
        await store.close()
    }

    func testRetryCannotChangeValidatedFullSourceFingerprintAtFixedLedger() async throws {
        let fixture = try CompletenessFixture(label: "fingerprint-retry")
        defer { fixture.remove() }
        let prepared = try fixture.preparedImport(index: 3)
        let first = JournalManagedLegacyImportBatch(
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            validatedInventorySourceFingerprint:
                prepared.inventory.sourceFingerprint,
            importHandoff: prepared.handoff,
            result: prepared.result,
            observedAtMilliseconds: 1_750_200_003
        )
        let changedFingerprint = String(repeating: "f", count: 64)
        XCTAssertNotEqual(
            changedFingerprint,
            prepared.inventory.sourceFingerprint
        )
        let mismatchedRetry = JournalManagedLegacyImportBatch(
            journalNamespaceID: fixture.namespaceID,
            migrationEpochDigest: fixture.migrationEpochDigest,
            validatedInventorySourceFingerprint: changedFingerprint,
            importHandoff: prepared.handoff,
            result: prepared.result,
            observedAtMilliseconds: 1_750_200_004
        )
        let store = try await fixture.createStore()

        let firstOutcome = try await store.applyLegacyImportBatch(first)
        XCTAssertEqual(firstOutcome, .committed(searchIndexed: true))
        do {
            _ = try await store.applyLegacyImportBatch(mismatchedRetry)
            XCTFail("A fixed ledger cannot be retried under a different full fingerprint")
        } catch {
            XCTAssertEqual(
                error as? JournalManagedStoreError,
                .operationEvidenceMismatch
            )
        }
        let persistedLedger = try await store.legacyImportLedger(
            migrationEpochDigest: fixture.migrationEpochDigest
        )
        XCTAssertEqual(persistedLedger, prepared.result.ledger)
        await store.close()
    }

    func testVerifiedRootCreateEvidenceIsCarriedIntoManagedSnapshot() throws {
        let fixture = try CompletenessFixture(label: "verified-created-at")
        defer { fixture.remove() }
        let pair = try fixture.versionedPair(index: 10)
        let event = try fixture.projectedRoot(pair: pair)
        let inventory = try fixture.inventory(event: event, pair: pair)
        let binding = try XCTUnwrap(
            inventory.bindings.first { $0.sourceEventHash == event.selfHash }
        )
        let expected = try XCTUnwrap(binding.verifiedCreatedAtMilliseconds)
        let handoff = try fixture.handoff(inventory: inventory)

        let result = try JournalLegacyManagedTranscoder().transcode(
            event: event,
            canonicalLegacyEventBytes: try event.canonicalJSONData(),
            context: handoff.context,
            migrationRole: .visibleRoot,
            validatedInventoryBinding: binding
        )
        let snapshot = try snapshot(result.managedEvent)

        XCTAssertEqual(snapshot.createdAtMilliseconds, expected)
        XCTAssertEqual(
            snapshot.createdAtProvenance,
            .verifiedLegacyRootCreate
        )
        XCTAssertNotEqual(
            snapshot.createdAtMilliseconds,
            snapshot.updatedAtMilliseconds + 1
        )
    }

    func testUnknownCreationEvidenceNeverInfersFromUpdatedAtOrJournalDay() throws {
        let fixture = try CompletenessFixture(label: "unknown-created-at")
        defer { fixture.remove() }
        let pair = try fixture.legacyPair(index: 11)
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: pair.entry,
            canonicalSidecarJSON: pair.sidecarBytes
        )
        let inventory = try fixture.inventory(event: event, pair: pair)
        let binding = try XCTUnwrap(
            inventory.bindings.first { $0.sourceEventHash == event.selfHash }
        )
        XCTAssertNil(binding.verifiedCreatedAtMilliseconds)
        let handoff = try fixture.handoff(inventory: inventory)

        let result = try JournalLegacyManagedTranscoder().transcode(
            event: event,
            canonicalLegacyEventBytes: try event.canonicalJSONData(),
            context: handoff.context,
            migrationRole: .visibleRoot,
            validatedInventoryBinding: binding
        )
        let snapshot = try snapshot(result.managedEvent)

        XCTAssertNil(snapshot.createdAtMilliseconds)
        XCTAssertEqual(snapshot.createdAtProvenance, .unknown)
        XCTAssertEqual(
            snapshot.updatedAtMilliseconds,
            Int64((pair.sidecar.updatedAt.timeIntervalSince1970 * 1_000).rounded())
        )
        XCTAssertEqual(snapshot.journalDay, pair.entry.locator.dateString)
    }

    private func snapshot(
        _ event: JournalManagedEventV1
    ) throws -> JournalManagedSnapshotV1 {
        guard case .snapshot(let snapshot) = event.payload else {
            throw CompletenessFailure.unexpectedPayload
        }
        return snapshot
    }
}

private enum CompletenessFailure: Error {
    case unexpectedPayload
}

private struct CompletenessPreparedImport {
    let inventory: JournalLegacyValidatedInventory
    let handoff: JournalLegacyShadowImportHandoff
    let result: JournalLegacyShadowImportBatchResult
}

private struct CompletenessPair {
    let entry: VersionedEntry
    let sidecar: JournalSidecar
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

private struct CompletenessFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "6", count: 64)
    let migrationEpochDigest = String(repeating: "7", count: 64)
    let migrationSeedDigest = String(repeating: "8", count: 64)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-import-completeness-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "store-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_200_000
            )
        )
    }

    func preparedImport(index: Int) throws -> CompletenessPreparedImport {
        let pair = try legacyPair(index: index)
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: pair.entry,
            canonicalSidecarJSON: pair.sidecarBytes
        )
        let inventory = try inventory(event: event, pair: pair)
        let handoff = try self.handoff(inventory: inventory)
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "task-owned-completeness"
        ).importBatch(
            handoff: handoff,
            artifacts: inventory.importerArtifacts,
            ledger: nil,
            maximumArtifactCount: 1
        )
        return CompletenessPreparedImport(
            inventory: inventory,
            handoff: handoff,
            result: result
        )
    }

    func inventory(
        event: JournalEntryBranchEvent,
        pair: CompletenessPair
    ) throws -> JournalLegacyValidatedInventory {
        try JournalLegacyValidatedInventory.freeze(
            branchEvents: [
                JournalLegacyRawBranchEventEvidence(
                    event: event,
                    canonicalBytes: try event.canonicalJSONData()
                ),
            ],
            exactPairCandidates: [pair.candidate],
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
    }

    func handoff(
        inventory: JournalLegacyValidatedInventory
    ) throws -> JournalLegacyShadowImportHandoff {
        try .freeze(
            artifacts: inventory.importerArtifacts,
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
    }

    func legacyPair(index: Int) throws -> CompletenessPair {
        let entryID = fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: "Completeness \(index)",
            updatedAt: Date(timeIntervalSince1970: 1_750_300_000 + Double(index))
        )
        let sidecarBytes = try encodeSidecar(sidecar)
        let markdown = try JournalMarkdownCodec.encodeLegacyBody(
            Data("Completeness body \(index)".utf8)
        )
        let revision = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: pairDigest(markdown: markdown, sidecar: sidecarBytes)
        )
        return CompletenessPair(
            entry: versionedEntry(
                entryID: entryID,
                locator: locator,
                sidecar: sidecar,
                body: "Completeness body \(index)",
                revision: revision
            ),
            sidecar: sidecar,
            markdownBytes: markdown,
            sidecarBytes: sidecarBytes
        )
    }

    func versionedPair(index: Int) throws -> CompletenessPair {
        let entryID = fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let body = "Verified root body \(index)"
        let revisionMarker = PersistedRevision(
            sequence: 1,
            writerID: "build-75-writer",
            operationID: fixedUUID(index + 100),
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        let sidecar = JournalSidecar(
            schemaVersion: 3,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: "Verified root",
            updatedAt: Date(timeIntervalSince1970: 1_750_400_000 + Double(index)),
            logicalEntryID: entryID,
            revision: revisionMarker,
            markdownBodyDigest: revisionMarker.observedDigest
        )
        let sidecarBytes = try encodeSidecar(sidecar)
        let markdown = try JournalMarkdownCodec.encode(
            body: body,
            entryID: entryID,
            revision: revisionMarker
        )
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: revisionMarker,
            observedDigest: pairDigest(markdown: markdown, sidecar: sidecarBytes)
        )
        return CompletenessPair(
            entry: versionedEntry(
                entryID: entryID,
                locator: locator,
                sidecar: sidecar,
                body: body,
                revision: revision
            ),
            sidecar: sidecar,
            markdownBytes: markdown,
            sidecarBytes: sidecarBytes
        )
    }

    func projectedRoot(pair: CompletenessPair) throws -> JournalEntryBranchEvent {
        let content = try JournalEntryBranchContent(
            versionedEntry: pair.entry,
            canonicalSidecarJSON: pair.sidecarBytes
        )
        let parts = pair.entry.locator.dateString.split(separator: "-")
        let base = "entries/\(parts[0])/\(parts[1])/\(pair.entry.locator.storageBasename)"
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: base + ".json",
                    newData: pair.sidecarBytes
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: base + ".md",
                    newData: pair.markdownBytes
                ),
            ]
        )
        return try JournalEntryBranchEvent.snapshot(
            operationID: fixedUUID(500),
            semanticCommandDigest: String(repeating: "a", count: 64),
            entryID: pair.entry.id,
            parentEventHashes: [],
            authorizationLineage: JournalWriterCapabilityLineage(
                lineageID: String(repeating: "b", count: 64),
                headEventHash: String(repeating: "c", count: 64),
                generation: 1
            ),
            writerAcknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: String(repeating: "d", count: 64),
                appBuild: 75,
                protocolVersion: .branchSnapshotV4
            ),
            projection: projection,
            content: content
        )
    }

    private func versionedEntry(
        entryID: EntryID,
        locator: StorageLocator,
        sidecar: JournalSidecar,
        body: String,
        revision: Revision
    ) -> VersionedEntry {
        VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: DateFormatting.day(from: locator.dateString)!,
                body: body,
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
    }

    private func encodeSidecar(_ sidecar: JournalSidecar) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(sidecar)
    }

    private func pairDigest(markdown: Data, sidecar: Data) -> String {
        var material = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &material)
        material.append(markdown)
        appendLength(sidecar.count, to: &material)
        material.append(sidecar)
        return JournalMarkdownCodec.bodyDigest(for: material)
    }

    private func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private func fixedEntryID(_ value: Int) -> EntryID {
        EntryID(rawValue: fixedUUID(value))
    }

    private func fixedUUID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "82000000-0000-4000-8000-%012d", value))!
    }
}
