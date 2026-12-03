import Foundation
import XCTest
@testable import LocalJournalCore

final class FoundationPrivacyTests: XCTestCase {
    func testDeterministicLegacyTranscodeConvergesAcrossIndependentInstances() throws {
        let fixture = try makeLegacyFixture()
        let first = JournalLegacyManagedTranscoder()
        let second = JournalLegacyManagedTranscoder()

        let firstResult = try first.transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )
        let secondResult = try second.transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )

        XCTAssertEqual(firstResult, secondResult)
        XCTAssertEqual(
            try firstResult.managedEvent.canonicalJSONData(),
            try secondResult.managedEvent.canonicalJSONData()
        )
        XCTAssertEqual(
            firstResult.managedEvent.selfHash,
            "67271881b77931711adb529decd237c9733b44aa91ac8b450f77641d47b83cb8"
        )
    }

    func testTranscodePreservesExactLegacyBytesAndBindsTheirDigest() throws {
        let fixture = try makeLegacyFixture()
        let before = fixture.canonicalBytes

        let result = try JournalLegacyManagedTranscoder().transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )

        XCTAssertEqual(fixture.canonicalBytes, before)
        XCTAssertEqual(try fixture.event.canonicalJSONData(), before)
        XCTAssertEqual(result.legacySourceDigest, result.managedEvent.legacySourceDigest)
        XCTAssertEqual(result.managedEvent.migrationRole, .visibleRoot)
        if case .deterministicMigration(let writer) = result.managedEvent.writerEvidence {
            XCTAssertEqual(writer.managedLineageID, context.managedLineageID)
            XCTAssertEqual(writer.migrationEpochDigest, context.migrationEpochDigest)
            XCTAssertEqual(writer.migrationManifestDigest, context.migrationManifestDigest)
        } else {
            XCTFail("Legacy transcode must use deterministic migration evidence")
        }
    }

    func testPortableMediaProjectionExcludesDeviceAndFilesystemSecrets() throws {
        let fixture = try makeLegacyFixture()
        let result = try JournalLegacyManagedTranscoder().transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )
        let snapshot = try snapshot(from: result.managedEvent)
        let media = try XCTUnwrap(snapshot.portableMediaReferences.first)
        let portableBytes = try media.canonicalJSONData()
        let portableText = try XCTUnwrap(
            String(data: portableBytes, encoding: .utf8)
        )

        XCTAssertEqual(snapshot.pinnedPortableMediaIDs, [media.portableMediaID])
        XCTAssertTrue(snapshot.hiddenPortableMediaIDs.isEmpty)
        XCTAssertEqual(media.kind, .image)
        XCTAssertEqual(media.pixelWidth, 4_032)
        XCTAssertEqual(media.pixelHeight, 3_024)
        XCTAssertEqual(media.managedBlobContentHash, String(repeating: "9", count: 64))
        for secret in fixture.secrets {
            XCTAssertFalse(portableText.contains(secret), "Leaked secret: \(secret)")
        }
        for forbiddenKey in [
            "localIdentifier", "originDevice", "deviceIdentifiers", "filename",
            "externalPath", "bookmark", "availability", "lastEditedDevice",
            "account",
        ] {
            XCTAssertFalse(
                portableText.localizedCaseInsensitiveContains(forbiddenKey)
            )
        }
    }

    func testBaselineDoesNotInventCreatedAtFromJournalDayOrUpdatedAt() throws {
        let fixture = try makeLegacyFixture()
        let result = try JournalLegacyManagedTranscoder().transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )
        let snapshot = try snapshot(from: result.managedEvent)

        XCTAssertNil(snapshot.createdAtMilliseconds)
        XCTAssertEqual(snapshot.createdAtProvenance, .unknown)
        XCTAssertEqual(snapshot.updatedAtMilliseconds, 1_750_000_000_000)
    }

    func testProjectedLegacyRootStillDoesNotInventCreatedAtFromUpdatedAt() throws {
        let fixture = try makeProjectedLegacyRootFixture()
        let result = try JournalLegacyManagedTranscoder().transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .visibleRoot
        )
        let snapshot = try snapshot(from: result.managedEvent)

        XCTAssertNotNil(fixture.event.projection)
        XCTAssertTrue(fixture.event.parentEventHashes.isEmpty)
        XCTAssertNil(snapshot.createdAtMilliseconds)
        XCTAssertEqual(snapshot.createdAtProvenance, .unknown)
        XCTAssertEqual(snapshot.updatedAtMilliseconds, 1_751_000_000_000)
    }

    func testMissingAndMismatchedCanonicalEvidenceFailClosed() throws {
        let fixture = try makeLegacyFixture()
        let transcoder = JournalLegacyManagedTranscoder()

        XCTAssertThrowsError(
            try transcoder.transcode(
                event: fixture.event,
                canonicalLegacyEventBytes: Data(),
                context: context,
                migrationRole: .visibleRoot
            )
        ) { error in
            XCTAssertEqual(error as? JournalLegacyManagedTranscodeError, .missingEvidence)
        }

        var mismatched = fixture.canonicalBytes
        mismatched.append(0x0a)
        XCTAssertThrowsError(
            try transcoder.transcode(
                event: fixture.event,
                canonicalLegacyEventBytes: mismatched,
                context: context,
                migrationRole: .visibleRoot
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyManagedTranscodeError,
                .canonicalEvidenceMismatch
            )
        }
    }

    func testFutureAndCorruptLegacyEventsFailClosedWithoutDeletingEvidence() throws {
        let fixture = try makeLegacyFixture()
        var future = fixture.event
        future.schemaVersion = JournalEntryBranchEvent.currentSchemaVersion + 1
        let retained = fixture.canonicalBytes

        XCTAssertThrowsError(
            try JournalLegacyManagedTranscoder().transcode(
                event: future,
                canonicalLegacyEventBytes: retained,
                context: context,
                migrationRole: .visibleRoot
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyManagedTranscodeError,
                .invalidLegacyEvent
            )
        }
        XCTAssertEqual(fixture.canonicalBytes, retained)

        var corrupt = fixture.event
        corrupt.selfHash = String(repeating: "0", count: 64)
        XCTAssertThrowsError(
            try JournalLegacyManagedTranscoder().transcode(
                event: corrupt,
                canonicalLegacyEventBytes: retained,
                context: context,
                migrationRole: .visibleRoot
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyManagedTranscodeError,
                .invalidLegacyEvent
            )
        }
        XCTAssertEqual(fixture.canonicalBytes, retained)
    }

    func testContentFreeDiagnosticsNeverIncludeLegacyContentOrIdentifiers() throws {
        let fixture = try makeLegacyFixture()
        var mismatched = fixture.canonicalBytes
        mismatched.append(contentsOf: fixture.secrets[0].utf8)

        do {
            _ = try JournalLegacyManagedTranscoder().transcode(
                event: fixture.event,
                canonicalLegacyEventBytes: mismatched,
                context: context,
                migrationRole: .visibleRoot
            )
            XCTFail("Expected transcode to fail")
        } catch {
            let diagnostic = String(describing: error)
            XCTAssertEqual(diagnostic, "canonicalEvidenceMismatch")
            XCTAssertFalse(diagnostic.contains(fixture.entryID.description))
            XCTAssertFalse(diagnostic.contains(fixture.title))
            XCTAssertFalse(diagnostic.contains(fixture.body))
            for secret in fixture.secrets {
                XCTAssertFalse(diagnostic.contains(secret))
            }
        }
    }

    func testDraftBaseAnchorIsMigrationOnlyAndInvisible() throws {
        let fixture = try makeLegacyFixture()
        let anchor = try JournalLegacyManagedTranscoder().transcode(
            event: fixture.event,
            canonicalLegacyEventBytes: fixture.canonicalBytes,
            context: context,
            migrationRole: .draftBaseAnchor
        ).managedEvent

        XCTAssertEqual(anchor.migrationRole, .draftBaseAnchor)
        XCTAssertTrue(try JournalManagedEventGraph.reduce([anchor]).heads.isEmpty)
        if case .deterministicMigration = anchor.writerEvidence {
            // Expected migration-only writer evidence.
        } else {
            XCTFail("Draft anchor used normal managed-writer evidence")
        }
    }

    func testTranscodeRejectsUnsafeOrIncompleteFrozenContext() throws {
        let fixture = try makeLegacyFixture()
        let invalidContexts = [
            JournalLegacyManagedTranscodeContext(
                journalNamespaceID: "not-a-digest",
                migrationEpochDigest: context.migrationEpochDigest,
                migrationSeedDigest: context.migrationSeedDigest,
                migrationManifestDigest: context.migrationManifestDigest,
                managedLineageID: context.managedLineageID,
                sourceProtocolVersion: 4
            ),
            JournalLegacyManagedTranscodeContext(
                journalNamespaceID: context.journalNamespaceID,
                migrationEpochDigest: "",
                migrationSeedDigest: context.migrationSeedDigest,
                migrationManifestDigest: context.migrationManifestDigest,
                managedLineageID: context.managedLineageID,
                sourceProtocolVersion: 4
            ),
        ]

        for invalid in invalidContexts {
            XCTAssertThrowsError(
                try JournalLegacyManagedTranscoder().transcode(
                    event: fixture.event,
                    canonicalLegacyEventBytes: fixture.canonicalBytes,
                    context: invalid,
                    migrationRole: .visibleRoot
                )
            ) { error in
                XCTAssertEqual(
                    error as? JournalLegacyManagedTranscodeError,
                    .invalidFrozenContext
                )
            }
        }
    }

    func testWrongManagedLineageForFrozenSeedFailsClosed() throws {
        let fixture = try makeLegacyFixture()
        let wrongLineage = JournalLegacyManagedTranscodeContext(
            journalNamespaceID: context.journalNamespaceID,
            migrationEpochDigest: context.migrationEpochDigest,
            migrationSeedDigest: context.migrationSeedDigest,
            migrationManifestDigest: context.migrationManifestDigest,
            managedLineageID: String(repeating: "0", count: 64),
            sourceProtocolVersion: context.sourceProtocolVersion
        )

        XCTAssertThrowsError(
            try JournalLegacyManagedTranscoder().transcode(
                event: fixture.event,
                canonicalLegacyEventBytes: fixture.canonicalBytes,
                context: wrongLineage,
                migrationRole: .visibleRoot
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalLegacyManagedTranscodeError,
                .invalidFrozenContext
            )
        }
    }

    private var context: JournalLegacyManagedTranscodeContext {
        try! .frozen(
            journalNamespaceID: String(repeating: "a", count: 64),
            migrationEpochDigest: String(repeating: "b", count: 64),
            migrationSeedDigest: String(repeating: "f", count: 64),
            migrationManifestDigest: String(repeating: "c", count: 64),
            sourceProtocolVersion: 4
        )
    }

    private func snapshot(
        from event: JournalManagedEventV1
    ) throws -> JournalManagedSnapshotV1 {
        guard case .snapshot(let snapshot) = event.payload else {
            throw TestFailure.unexpectedPayload
        }
        return snapshot
    }

    private func makeLegacyFixture() throws -> LegacyFixture {
        let entryID = EntryID(
            rawValue: UUID(uuidString: "80000000-0000-4000-8000-000000000001")!
        )
        let dateString = "2026-07-11"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let media = MediaRef(
            schemaVersion: 3,
            globalKey: "global-key-secret",
            cloudIdentifier: "cloud-id-secret",
            localIdentifier: "photokit-local-secret",
            originDeviceID: "origin-device-secret",
            creationDate: Date(timeIntervalSince1970: 1_740_000_000),
            mediaType: .photo,
            filename: "IMG_PRIVATE_0001.HEIC",
            pixelWidth: 4_032,
            pixelHeight: 3_024,
            externalPath: "/Users/private/Photos/IMG_PRIVATE_0001.HEIC",
            externalBookmark: Data("bookmark-secret".utf8),
            externalFileSize: 8_000_000,
            externalContentHash: String(repeating: "9", count: 64),
            latitude: 47.6,
            longitude: -122.3,
            availabilityStatus: .localOriginal,
            availabilityProgress: 1,
            availabilityUpdatedAt: Date(timeIntervalSince1970: 1_750_000_001),
            availabilityDetail: "availability-secret",
            deviceIdentifiers: [
                "origin-device-secret": MediaDeviceIdentifier(
                    localIdentifier: "device-map-local-secret",
                    displayName: "Private Mac",
                    lastSeenAt: Date(timeIntervalSince1970: 1_750_000_002)
                ),
            ],
            availabilityByDevice: [:]
        )
        let title = "Private title should remain only journal content"
        let body = "Private body should remain only journal content"
        let sidecar = JournalSidecar(
            entryID: locator.storageBasename,
            date: dateString,
            title: title,
            isStarred: true,
            pinnedMedia: [media],
            hiddenMedia: [],
            mediaRefs: [media],
            isTrashed: false,
            lastEditedDevice: "last-edited-device-secret",
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
        )
        let entry = JournalEntry(
            date: try XCTUnwrap(DateFormatting.day(from: dateString)),
            body: body,
            sidecar: sidecar,
            entryID: locator.storageBasename
        )
        let versioned = VersionedEntry(
            id: entryID,
            entry: entry,
            revision: try .legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: String(repeating: "e", count: 64)
            ),
            locator: locator
        )
        let sidecarEncoder = JSONEncoder()
        sidecarEncoder.dateEncodingStrategy = .iso8601
        sidecarEncoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let canonicalSidecar = try sidecarEncoder.encode(sidecar)
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: versioned,
            canonicalSidecarJSON: canonicalSidecar
        )
        return LegacyFixture(
            event: event,
            canonicalBytes: try event.canonicalJSONData(),
            entryID: entryID,
            title: title,
            body: body,
            secrets: [
                "global-key-secret",
                "cloud-id-secret",
                "photokit-local-secret",
                "origin-device-secret",
                "device-map-local-secret",
                "IMG_PRIVATE_0001.HEIC",
                "/Users/private/Photos/IMG_PRIVATE_0001.HEIC",
                "bookmark-secret",
                "availability-secret",
                "last-edited-device-secret",
                "Private Mac",
            ]
        )
    }

    private func makeProjectedLegacyRootFixture() throws -> LegacyFixture {
        let entryID = EntryID(
            rawValue: UUID(uuidString: "81000000-0000-4000-8000-000000000001")!
        )
        let operationID = UUID(
            uuidString: "81000000-0000-4000-8000-000000000002"
        )!
        let dateString = "2026-07-12"
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let body = "Projected root body"
        let persistedRevision = PersistedRevision(
            sequence: 1,
            writerID: "legacy-writer-secret",
            operationID: operationID,
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        let sidecar = JournalSidecar(
            schemaVersion: 3,
            entryID: locator.storageBasename,
            date: dateString,
            title: "Projected root title",
            lastEditedDevice: "legacy-device-secret",
            updatedAt: Date(timeIntervalSince1970: 1_751_000_000),
            logicalEntryID: entryID,
            revision: persistedRevision,
            markdownBodyDigest: persistedRevision.observedDigest
        )
        let markdown = try JournalMarkdownCodec.encode(
            body: body,
            entryID: entryID,
            revision: persistedRevision
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        var pairMaterial = Data("LocalJournalPairDigestV1\0".utf8)
        appendLength(markdown.count, to: &pairMaterial)
        pairMaterial.append(markdown)
        appendLength(sidecarBytes.count, to: &pairMaterial)
        pairMaterial.append(sidecarBytes)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: persistedRevision,
            observedDigest: JournalMarkdownCodec.bodyDigest(for: pairMaterial)
        )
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
        let yearMonth = dateString.split(separator: "-")
        let base = "entries/\(yearMonth[0])/\(yearMonth[1])/\(locator.storageBasename)"
        let projection = try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(base).json",
                    newData: sidecarBytes
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: "\(base).md",
                    newData: markdown
                ),
            ]
        )
        let content = try JournalEntryBranchContent(
            versionedEntry: versioned,
            canonicalSidecarJSON: sidecarBytes
        )
        let event = try JournalEntryBranchEvent.snapshot(
            operationID: operationID,
            semanticCommandDigest: String(repeating: "4", count: 64),
            entryID: entryID,
            parentEventHashes: [],
            authorizationLineage: JournalWriterCapabilityLineage(
                lineageID: String(repeating: "5", count: 64),
                headEventHash: String(repeating: "6", count: 64),
                generation: 1
            ),
            writerAcknowledgement: JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: String(repeating: "7", count: 64),
                appBuild: 76,
                protocolVersion: .branchSnapshotV4
            ),
            projection: projection,
            content: content
        )
        return LegacyFixture(
            event: event,
            canonicalBytes: try event.canonicalJSONData(),
            entryID: entryID,
            title: sidecar.title,
            body: body,
            secrets: [
                locator.storageBasename,
                "legacy-writer-secret",
                "legacy-device-secret",
            ]
        )
    }

    private func appendLength(_ count: Int, to data: inout Data) {
        var value = UInt64(count).bigEndian
        Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
    }
}

private struct LegacyFixture {
    let event: JournalEntryBranchEvent
    let canonicalBytes: Data
    let entryID: EntryID
    let title: String
    let body: String
    let secrets: [String]
}

private enum TestFailure: Error {
    case unexpectedPayload
}
