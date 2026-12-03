import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyValidatedInventoryTests: XCTestCase {
    func testDerivesVisibleConflictTombstoneAndHistoryAbsentArtifacts() throws {
        let conflictID = fixedEntryID(1)
        let first = try makeLegacyPair(index: 1, entryID: conflictID, body: "first")
        let second = try makeLegacyPair(index: 2, entryID: conflictID, body: "second")
        let firstHead = try JournalEntryBranchEvent.deterministicBaseline(
            for: first.entry,
            canonicalSidecarJSON: first.sidecarBytes
        )
        let secondHead = try JournalEntryBranchEvent.deterministicBaseline(
            for: second.entry,
            canonicalSidecarJSON: second.sidecarBytes
        )
        let tombstone = try makeTombstone(index: 3)
        let pairOnly = try makeLegacyPair(index: 4, entryID: fixedEntryID(4))

        let inventory = try freeze(
            events: [firstHead, secondHead, tombstone],
            pairs: [first.candidate, pairOnly.candidate]
        )

        XCTAssertEqual(inventory.importerArtifacts.count, 4)
        XCTAssertEqual(
            inventory.bindings.filter { $0.rootKind == .conflict }.count,
            2
        )
        XCTAssertEqual(
            inventory.bindings.filter { $0.rootKind == .tombstone }.count,
            1
        )
        XCTAssertEqual(
            inventory.bindings.filter { $0.rootKind == .historyAbsentVisible }.count,
            1
        )
        XCTAssertTrue(inventory.quarantines.isEmpty)
        XCTAssertEqual(inventory.sourceFingerprint.count, 64)
    }

    func testGraphDerivedCreationEvidenceAndHistoricalDraftAnchorAreExact() throws {
        let rootPair = try makeVersionedPair(index: 10, body: "created")
        let root = try makeProjectedSnapshot(pair: rootPair, parents: [])
        let currentPair = try makeVersionedPair(index: 11, entryID: rootPair.entry.id, body: "edited")
        let current = try makeProjectedSnapshot(
            pair: currentPair,
            parents: [root.selfHash]
        )
        let rootID = JournalRootID(identityMaterial: "fixture-root")
        let historicalDraft = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: fixedUUID(700),
            generation: 1,
            entryID: rootPair.entry.id,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "draft",
            body: "draft body",
            baseRevision: rootPair.entry.revision,
            updatedAt: Date(timeIntervalSince1970: 1_750_100_000)
        )
        let currentDraft = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: fixedUUID(701),
            generation: 1,
            entryID: currentPair.entry.id,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "current draft",
            body: "current body",
            baseRevision: currentPair.entry.revision,
            updatedAt: Date(timeIntervalSince1970: 1_750_100_001)
        )
        let unknownRevision = try Revision.legacy(
            entryID: fixedEntryID(99),
            locator: try StorageLocator.current(
                entryID: fixedEntryID(99),
                dateString: "2026-07-22"
            ),
            observedDigest: String(repeating: "f", count: 64)
        )
        let unknownDraft = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: fixedUUID(702),
            generation: 1,
            entryID: fixedEntryID(99),
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-22")),
            title: "unknown",
            body: "manual",
            baseRevision: unknownRevision,
            updatedAt: Date(timeIntervalSince1970: 1_750_100_002)
        )

        let inventory = try freeze(
            events: [current, root],
            pairs: [currentPair.candidate],
            drafts: [
                .editorRecovery(historicalDraft),
                .editorRecovery(currentDraft),
                .editorRecovery(unknownDraft),
            ]
        )

        let currentBinding = try XCTUnwrap(
            inventory.bindings.first { $0.sourceEventHash == current.selfHash }
        )
        XCTAssertEqual(
            currentBinding.verifiedCreatedAtMilliseconds,
            rootPair.sidecar.updatedAt.millisecondsSince1970
        )
        XCTAssertEqual(
            inventory.drafts.filter { $0.baseDisposition == .draftBaseAnchor }.count,
            1
        )
        XCTAssertEqual(
            inventory.drafts.filter { $0.baseDisposition == .visibleRoot }.count,
            1
        )
        XCTAssertEqual(
            inventory.drafts.filter { $0.baseDisposition == .manualRecoveryRequired }.count,
            1
        )
        XCTAssertEqual(
            inventory.importerArtifacts.filter {
                $0.sourceKind == .draftBaseAnchor
            }.count,
            1
        )
    }

    func testIncompleteLegacyOperationCannotBeDeclaredCompleteByCaller() throws {
        let pair = try makeVersionedPair(index: 20)
        var event = try makeProjectedSnapshot(pair: pair, parents: [])
        event.operationEntryIDs = [event.entryID, fixedEntryID(21)].sorted {
            $0.description < $1.description
        }
        event.selfHash = try event.recomputedSelfHash()

        XCTAssertThrowsError(
            try freeze(events: [event], pairs: [pair.candidate])
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .incompleteOperation
            )
        }
    }

    func testMissingParentIsRejectedByExistingBranchGraphValidator() throws {
        let pair = try makeVersionedPair(index: 30)
        let missing = String(repeating: "9", count: 64)
        let event = try makeProjectedSnapshot(pair: pair, parents: [missing])

        XCTAssertThrowsError(
            try freeze(events: [event], pairs: [pair.candidate])
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .invalidBranchGraph
            )
        }
    }

    func testCanonicalDivergenceAndFutureSidecarAreHardNoGo() throws {
        let pair = try makeVersionedPair(index: 40)
        let event = try makeProjectedSnapshot(pair: pair, parents: [])
        let divergence = JournalEntryCanonicalDivergence(
            entryID: pair.entry.id,
            authoritativeEventHash: event.selfHash,
            locator: pair.entry.locator,
            artifact: .sidecar,
            expectation: .active,
            kind: .contentMismatch
        )
        XCTAssertThrowsError(
            try freeze(
                events: [event],
                pairs: [pair.candidate],
                divergences: [divergence]
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .canonicalDivergence
            )
        }

        let future = JournalLegacyRawExactPairCandidate(
            locator: pair.entry.locator,
            markdownBytes: pair.markdownBytes,
            sidecarBytes: Data(
                #"{"schemaVersion":99,"date":"2026-07-22"}"#.utf8
            )
        )
        XCTAssertThrowsError(try freeze(events: [], pairs: [future])) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .unsupportedFutureSidecar(99)
            )
        }
    }

    func testHalfPairRequiresExactQuarantineEvidenceAndIsFingerprintBound() throws {
        let pair = try makeLegacyPair(index: 50)
        let half = JournalLegacyRawExactPairCandidate(
            locator: pair.entry.locator,
            markdownBytes: pair.markdownBytes,
            sidecarBytes: nil
        )
        XCTAssertThrowsError(try freeze(events: [], pairs: [half])) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .unquarantinedPair
            )
        }

        let quarantine = JournalLegacyRawQuarantineEvidence(
            candidate: half,
            reason: .missingSidecarRetained
        )
        let inventory = try freeze(
            events: [],
            pairs: [half],
            quarantines: [quarantine]
        )
        XCTAssertTrue(inventory.importerArtifacts.isEmpty)
        XCTAssertEqual(inventory.quarantines.count, 1)
        XCTAssertEqual(
            inventory.quarantines[0].candidateEvidenceDigest,
            half.evidenceDigest
        )
    }

    func testCanonicalEventBytesAndVisiblePairCannotBeSpoofed() throws {
        let pair = try makeVersionedPair(index: 60)
        let event = try makeProjectedSnapshot(pair: pair, parents: [])
        var changed = try event.canonicalJSONData()
        changed.append(0)
        let raw = JournalLegacyRawBranchEventEvidence(
            event: event,
            canonicalBytes: changed
        )
        XCTAssertThrowsError(
            try JournalLegacyValidatedInventory.freeze(
                branchEvents: [raw],
                exactPairCandidates: [pair.candidate],
                quarantineEvidence: [],
                drafts: [],
                canonicalDivergences: []
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .canonicalEventMismatch
            )
        }

        let otherPair = try makeVersionedPair(
            index: 61,
            entryID: pair.entry.id,
            body: "different projection"
        )
        XCTAssertThrowsError(
            try freeze(events: [event], pairs: [otherPair.candidate])
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyValidatedInventoryError,
                .canonicalDivergence
            )
        }
    }

    func testFrozenFingerprintBindingsAndArtifactsAreOrderIndependent() throws {
        let firstPair = try makeVersionedPair(index: 70)
        let secondPair = try makeVersionedPair(index: 71)
        let first = try makeProjectedSnapshot(pair: firstPair, parents: [])
        let second = try makeProjectedSnapshot(pair: secondPair, parents: [])

        let forward = try freeze(
            events: [first, second],
            pairs: [firstPair.candidate, secondPair.candidate]
        )
        let reverse = try freeze(
            events: [second, first],
            pairs: [secondPair.candidate, firstPair.candidate]
        )

        XCTAssertEqual(forward.sourceFingerprint, reverse.sourceFingerprint)
        XCTAssertEqual(forward.bindings, reverse.bindings)
        XCTAssertEqual(forward.importerArtifacts, reverse.importerArtifacts)
        XCTAssertEqual(forward.drafts, reverse.drafts)
        XCTAssertEqual(forward.quarantines, reverse.quarantines)
    }

    private func freeze(
        events: [JournalEntryBranchEvent],
        pairs: [JournalLegacyRawExactPairCandidate],
        quarantines: [JournalLegacyRawQuarantineEvidence] = [],
        drafts: [JournalLegacyRawDraftEvidence] = [],
        divergences: [JournalEntryCanonicalDivergence] = []
    ) throws -> JournalLegacyValidatedInventory {
        try JournalLegacyValidatedInventory.freeze(
            branchEvents: try events.map {
                JournalLegacyRawBranchEventEvidence(
                    event: $0,
                    canonicalBytes: try $0.canonicalJSONData()
                )
            },
            exactPairCandidates: pairs,
            quarantineEvidence: quarantines,
            drafts: drafts,
            canonicalDivergences: divergences
        )
    }

    private func makeLegacyPair(
        index: Int,
        entryID: EntryID? = nil,
        body: String = "legacy body"
    ) throws -> PairFixture {
        let entryID = entryID ?? fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: "title \(index)",
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let markdownBytes = try JournalMarkdownCodec.encodeLegacyBody(Data(body.utf8))
        let revision = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: pairDigest(markdownBytes, sidecarBytes)
        )
        return PairFixture(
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
            markdownBytes: markdownBytes,
            sidecarBytes: sidecarBytes
        )
    }

    private func makeVersionedPair(
        index: Int,
        entryID: EntryID? = nil,
        body: String = "versioned body"
    ) throws -> PairFixture {
        let entryID = entryID ?? fixedEntryID(index)
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let persisted = PersistedRevision(
            sequence: UInt64(index + 1),
            writerID: "fixture-writer",
            operationID: fixedUUID(index + 100),
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        let sidecar = JournalSidecar(
            schemaVersion: 3,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: "title \(index)",
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index)),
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
        return PairFixture(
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
            markdownBytes: markdownBytes,
            sidecarBytes: sidecarBytes
        )
    }

    private func makeProjectedSnapshot(
        pair: PairFixture,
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
            operationID: fixedUUID(Int(pair.entry.revision.sequence) + 300),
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

    private func makeTombstone(index: Int) throws -> JournalEntryBranchEvent {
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
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }

    private func fixedEntryID(_ value: Int) -> EntryID {
        EntryID(rawValue: fixedUUID(value))
    }

    private func fixedUUID(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "80000000-0000-4000-8000-%012d", value))!
    }
}

private struct PairFixture {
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

private extension Date {
    var millisecondsSince1970: Int64 {
        Int64((timeIntervalSince1970 * 1_000).rounded())
    }
}
