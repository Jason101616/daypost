import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyImportTests: XCTestCase {
    func testClassifiesSupportedLegacySidecarsAndRejectsFutureOrCorruptBytes() throws {
        XCTAssertEqual(
            JournalLegacyShadowImporter.classifySidecar(try sidecarBytes(version: 1)),
            .supportedV1
        )
        XCTAssertEqual(
            JournalLegacyShadowImporter.classifySidecar(try sidecarBytes(version: 2)),
            .supportedV2
        )
        XCTAssertEqual(
            JournalLegacyShadowImporter.classifySidecar(try sidecarBytes(version: 3)),
            .supportedV3
        )
        XCTAssertEqual(
            JournalLegacyShadowImporter.classifySidecar(
                Data(#"{"schemaVersion":4,"date":"2026-07-22"}"#.utf8)
            ),
            .unsupportedFuture(version: 4)
        )
        XCTAssertEqual(
            JournalLegacyShadowImporter.classifySidecar(Data("not-json".utf8)),
            .corrupt
        )
    }

    func testFrozenHandoffFailsClosedForPartialUnmaterializedAndIncompleteInputs() throws {
        let complete = try makeArtifact(index: 1, sidecarVersion: 2)

        XCTAssertThrowsError(
            try freeze([
                complete.with(pairState: .missingMarkdown),
            ])
        ) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .incompletePair)
        }
        XCTAssertThrowsError(
            try freeze([
                complete.with(materializationState: .placeholder),
            ])
        ) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .unmaterializedSource)
        }
        XCTAssertThrowsError(
            try freeze([
                complete.with(operationState: .incomplete),
            ])
        ) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .incompleteOperation)
        }
    }

    func testFrozenHandoffRejectsFutureAndCorruptSidecarEvidence() throws {
        let complete = try makeArtifact(index: 2, sidecarVersion: 2)
        let future = complete.with(
            canonicalSidecarBytes: Data(
                #"{"schemaVersion":99,"date":"2026-07-22"}"#.utf8
            )
        )
        let corrupt = complete.with(
            canonicalSidecarBytes: Data("not-json".utf8)
        )

        XCTAssertThrowsError(try freeze([future])) { error in
            XCTAssertEqual(
                error as? JournalLegacyShadowImportError,
                .unsupportedSidecarVersion(99)
            )
        }
        XCTAssertThrowsError(try freeze([corrupt])) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .corruptSidecar)
        }
    }

    func testMissingHandoffAndSourceMutationAreRejectedBeforeImport() throws {
        let artifact = try makeArtifact(index: 3, sidecarVersion: 2)
        let importer = JournalLegacyShadowImporter(localDeviceIdentity: "device-a")

        XCTAssertThrowsError(
            try importer.importBatch(
                handoff: nil,
                artifacts: [artifact],
                ledger: nil,
                maximumArtifactCount: 1
            )
        ) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .missingHandoff)
        }

        let handoff = try freeze([artifact])
        var changedBytes = artifact.canonicalLegacyEventBytes
        changedBytes.append(0)
        let changed = artifact.with(canonicalLegacyEventBytes: changedBytes)
        XCTAssertThrowsError(
            try importer.importBatch(
                handoff: handoff,
                artifacts: [changed],
                ledger: nil,
                maximumArtifactCount: 1
            )
        ) { error in
            XCTAssertEqual(error as? JournalLegacyShadowImportError, .sourceManifestMismatch)
        }
    }

    func testFrozenNamespaceManifestHandoffRoundTripsCanonicalBytes() throws {
        let artifacts = try [
            makeArtifact(index: 4, sidecarVersion: 1),
            makeArtifact(index: 5, sidecarVersion: 3),
        ]
        let handoff = try freeze(artifacts)

        let bytes = try handoff.canonicalJSONData()
        let decoded = try JournalLegacyShadowImportHandoff
            .decodeCanonicalJSONData(bytes)

        XCTAssertEqual(decoded, handoff)
        XCTAssertEqual(try decoded.canonicalJSONData(), bytes)
        XCTAssertEqual(
            decoded.context.journalNamespaceID,
            String(repeating: "a", count: 64)
        )
        XCTAssertNil(bytes.range(of: Data("device".utf8)))
    }

    func testBoundedCursorRestartsAtEveryBoundaryAndConvergesExactly() throws {
        let artifacts = try [
            makeArtifact(index: 10, sidecarVersion: 1, title: "same day"),
            makeArtifact(index: 11, sidecarVersion: 2, title: "Moved / Trash"),
            makeArtifact(index: 12, sidecarVersion: 3, title: "Unicode 日记 📝"),
        ]
        let handoff = try freeze(artifacts)
        let reference = try importToCompletion(
            importer: JournalLegacyShadowImporter(localDeviceIdentity: "reference"),
            handoff: handoff,
            artifacts: artifacts,
            initialLedger: nil
        )

        for interruptionCursor in 0...artifacts.count {
            var ledger: JournalLegacyShadowImportLedger?
            var generator = SeededGenerator(seed: 7)
            let shuffled = artifacts.shuffled(using: &generator)
            let firstImporter = JournalLegacyShadowImporter(
                localDeviceIdentity: "before-\(interruptionCursor)"
            )
            for _ in 0..<interruptionCursor {
                ledger = try firstImporter.importBatch(
                    handoff: handoff,
                    artifacts: Array(artifacts.reversed()),
                    ledger: ledger,
                    maximumArtifactCount: 1
                ).ledger
            }

            let resumed = try importToCompletion(
                importer: JournalLegacyShadowImporter(
                    localDeviceIdentity: "after-\(interruptionCursor)"
                ),
                handoff: handoff,
                artifacts: shuffled,
                initialLedger: ledger
            )
            XCTAssertEqual(resumed, reference, "cursor \(interruptionCursor)")
            XCTAssertTrue(resumed.isComplete)
            XCTAssertEqual(resumed.importedArtifactCount, artifacts.count)
        }
    }

    func testRepeatedCompleteImportIsAContentFreeFixedPoint() throws {
        let artifacts = try [
            makeArtifact(index: 20, sidecarVersion: 1),
            makeArtifact(index: 21, sidecarVersion: 3),
        ]
        let handoff = try freeze(artifacts)
        let importer = JournalLegacyShadowImporter(localDeviceIdentity: "fixture-mac")
        let first = try importer.importBatch(
            handoff: handoff,
            artifacts: artifacts,
            ledger: nil,
            maximumArtifactCount: 100
        )
        let repeated = try importer.importBatch(
            handoff: handoff,
            artifacts: artifacts,
            ledger: first.ledger,
            maximumArtifactCount: 100
        )

        XCTAssertEqual(first.ledger, repeated.ledger)
        XCTAssertFalse(first.importedEvents.isEmpty)
        XCTAssertTrue(repeated.importedEvents.isEmpty)
        XCTAssertEqual(first.parityReport, repeated.parityReport)
        XCTAssertTrue(repeated.parityReport.isComplete)
        XCTAssertEqual(repeated.parityReport.unmappedArtifactCount, 0)
    }

    func testSameFrozenManifestProducesIdenticalPortableOutputAcrossDevices() throws {
        let artifacts = try [
            makeArtifact(index: 30, sidecarVersion: 1, title: "Device-neutral"),
            makeArtifact(index: 31, sidecarVersion: 3, title: "🌍"),
        ]
        let handoff = try freeze(artifacts)

        let first = try JournalLegacyShadowImporter(
            localDeviceIdentity: "MacBook-Pro-private-name"
        ).importBatch(
            handoff: handoff,
            artifacts: artifacts,
            ledger: nil,
            maximumArtifactCount: 100
        )
        let second = try JournalLegacyShadowImporter(
            localDeviceIdentity: "iPhone-private-name"
        ).importBatch(
            handoff: handoff,
            artifacts: Array(artifacts.reversed()),
            ledger: nil,
            maximumArtifactCount: 100
        )

        XCTAssertEqual(first.ledger, second.ledger)
        XCTAssertEqual(first.parityReport, second.parityReport)
        XCTAssertEqual(
            try first.importedEvents.map { try $0.canonicalJSONData() },
            try second.importedEvents.map { try $0.canonicalJSONData() }
        )
        XCTAssertNil(
            first.ledger.canonicalJSONData().range(of: Data("private-name".utf8))
        )
    }

    func testCompleteLegacyMultiEntryOperationBecomesIndependentSingleMemberRoots() throws {
        var first = try makeArtifact(index: 40, sidecarVersion: 2)
        var second = try makeArtifact(index: 41, sidecarVersion: 2)
        let members = [first.event.entryID, second.event.entryID].sorted {
            $0.description < $1.description
        }
        let operationID = UUID(uuidString: "90000000-0000-4000-8000-000000000001")!
        let semanticDigest = String(repeating: "9", count: 64)
        first = try first.declaringLegacyOperation(
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            members: members
        )
        second = try second.declaringLegacyOperation(
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            members: members
        )
        let artifacts = [first, second]
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "coordinator"
        ).importBatch(
            handoff: try freeze(artifacts),
            artifacts: artifacts,
            ledger: nil,
            maximumArtifactCount: 10
        )

        XCTAssertEqual(result.importedEvents.count, 2)
        XCTAssertTrue(result.importedEvents.allSatisfy { $0.operationEntryIDs == nil })
        XCTAssertEqual(Set(result.importedEvents.map(\.entryID)), Set(members))
        XCTAssertEqual(Set(result.importedEvents.map(\.legacySourceDigest)).count, 2)
    }

    func testEmptyManifestCompletesWithoutInventingEvents() throws {
        let handoff = try freeze([])
        let result = try JournalLegacyShadowImporter(
            localDeviceIdentity: "empty-fixture"
        ).importBatch(
            handoff: handoff,
            artifacts: [],
            ledger: nil,
            maximumArtifactCount: 1
        )

        XCTAssertTrue(result.importedEvents.isEmpty)
        XCTAssertTrue(result.ledger.isComplete)
        XCTAssertTrue(result.parityReport.isComplete)
        XCTAssertEqual(result.parityReport.totalArtifactCount, 0)
    }

    private func freeze(
        _ artifacts: [JournalLegacyShadowImportArtifact]
    ) throws -> JournalLegacyShadowImportHandoff {
        try .freeze(
            artifacts: artifacts,
            journalNamespaceID: String(repeating: "a", count: 64),
            migrationEpochDigest: String(repeating: "b", count: 64),
            migrationSeedDigest: String(repeating: "c", count: 64),
            sourceProtocolVersion: 4
        )
    }

    private func importToCompletion(
        importer: JournalLegacyShadowImporter,
        handoff: JournalLegacyShadowImportHandoff,
        artifacts: [JournalLegacyShadowImportArtifact],
        initialLedger: JournalLegacyShadowImportLedger?
    ) throws -> JournalLegacyShadowImportLedger {
        var ledger = initialLedger
        while ledger?.isComplete != true {
            ledger = try importer.importBatch(
                handoff: handoff,
                artifacts: artifacts,
                ledger: ledger,
                maximumArtifactCount: 1
            ).ledger
        }
        return try XCTUnwrap(ledger)
    }

    private func makeArtifact(
        index: Int,
        sidecarVersion: Int,
        title: String = "Fixture"
    ) throws -> JournalLegacyShadowImportArtifact {
        let suffix = String(format: "%012d", index)
        let entryID = EntryID(
            rawValue: UUID(uuidString: "70000000-0000-4000-8000-\(suffix)")!
        )
        let dateString = "2026-07-22"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let body = "Body \(index) 🧪"
        let sidecar: JournalSidecar
        let revision: Revision
        if sidecarVersion == 3 {
            let operationID = UUID(
                uuidString: "71000000-0000-4000-8000-\(suffix)"
            )!
            let persisted = PersistedRevision(
                sequence: 1,
                writerID: "fixture-writer",
                operationID: operationID,
                observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
            )
            sidecar = JournalSidecar(
                schemaVersion: 3,
                entryID: locator.storageBasename,
                date: dateString,
                title: title,
                lastEditedDevice: "fixture-only",
                updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index)),
                logicalEntryID: entryID,
                revision: persisted,
                markdownBodyDigest: persisted.observedDigest
            )
            revision = try Revision(
                entryID: entryID,
                locator: locator,
                persistedRevision: persisted,
                observedDigest: String(repeating: "d", count: 64)
            )
        } else {
            sidecar = JournalSidecar(
                schemaVersion: sidecarVersion,
                entryID: locator.storageBasename,
                date: dateString,
                title: title,
                lastEditedDevice: "fixture-only",
                updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
            )
            revision = try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(repeating: "e", count: 64)
            )
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let exactSidecar = try encoder.encode(sidecar)
        let versioned = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: try XCTUnwrap(DateFormatting.day(from: dateString)),
                body: body,
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: versioned,
            canonicalSidecarJSON: exactSidecar
        )
        return JournalLegacyShadowImportArtifact(
            sourceKind: .branchHead,
            event: event,
            canonicalLegacyEventBytes: try event.canonicalJSONData(),
            canonicalSidecarBytes: exactSidecar,
            migrationRole: .visibleRoot,
            pairState: .complete,
            operationState: .complete,
            materializationState: .materialized
        )
    }

    private func sidecarBytes(version: Int) throws -> Data {
        if version == 3 {
            return try makeArtifact(index: 90, sidecarVersion: 3)
                .canonicalSidecarBytes!
        }
        let sidecar = JournalSidecar(
            schemaVersion: version,
            entryID: "2026-07-22",
            date: "2026-07-22",
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(sidecar)
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1
        return state
    }
}
