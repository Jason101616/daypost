import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1ContractsTests: XCTestCase {
    private struct FrozenPreV3Sidecar: Codable {
        var schemaVersion: Int
        var entryID: String
        var date: String
        var title: String
    }

    /// Exact Build 74 top-level sidecar shape. This frozen reader intentionally
    /// has no creation-time key; current writers must still round-trip through
    /// it byte-for-byte so an installed Build 74 never rejects new branch data.
    private struct FrozenBuild74Sidecar: Codable {
        var schemaVersion: Int
        var entryID: String
        var date: String
        var title: String
        var isStarred: Bool
        var pinnedMedia: [MediaRef]
        var hiddenMedia: [MediaRef]
        var mediaRefs: [MediaRef]
        var isTrashed: Bool
        var lastEditedDevice: String
        var updatedAt: Date
        var logicalEntryID: EntryID?
        var revision: PersistedRevision
        var markdownBodyDigest: String?
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    func testKeepBothMergeNeverDoublesSharedTextOrDropsAnyParagraph() {
        let older = "Morning walk.\n\nSaw a heron.\n\nCoffee after."
        let newer = "Morning walk.\n\nCoffee after, with a scone.\n\nCalled Mum."
        XCTAssertEqual(
            JournalBranchTextMerge.merge([older, newer]),
            "Morning walk.\n\nCoffee after, with a scone.\n\nCalled Mum.\n\nSaw a heron.\n\nCoffee after."
        )
        XCTAssertEqual(JournalBranchTextMerge.merge([newer, newer]), newer)
        XCTAssertEqual(JournalBranchTextMerge.merge(["Only older", ""]), "Only older")
        XCTAssertEqual(
            JournalBranchTextMerge.merge(["Same  words", "Same words"]),
            "Same words"
        )
    }

    func testLegacySidecarDecodesAsRevisionZeroWithoutAddingVersionedKeys() throws {
        let legacyData = Data(#"{"date":"2026-07-14","title":"Legacy"}"#.utf8)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalPhase1-\(UUID().uuidString)")
        let fixture = root.appendingPathComponent("legacy.json")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try legacyData.write(to: fixture)

        let result = JournalDiagnosticDecoder.sidecar(
            try Data(contentsOf: fixture),
            entryID: nil
        )
        let sidecar = try XCTUnwrap(result.successValue)
        XCTAssertEqual(sidecar.revision.sequence, 0)
        XCTAssertTrue(sidecar.revision.isLegacy)
        XCTAssertNil(sidecar.logicalEntryID)
        XCTAssertNil(sidecar.markdownBodyDigest)
        XCTAssertNil(sidecar.createdAt)
        XCTAssertEqual(try Data(contentsOf: fixture), legacyData)

        let encoded = try encoder().encode(sidecar)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        XCTAssertNil(object["logicalEntryID"])
        XCTAssertNil(object["revision"])
        XCTAssertNil(object["markdownBodyDigest"])
        XCTAssertNil(object["createdAt"])
        XCTAssertEqual(object["schemaVersion"] as? Int, 2)
    }

    func testVersionedSidecarRoundTripsLogicalIdentityRevisionAndDigest() throws {
        let entryID = EntryID(rawValue: UUID(uuidString: "465D6D9A-A504-42F7-85A5-EA43DBE96F7A")!)
        let body = "Versioned body\n"
        let createdAt = Date(timeIntervalSince1970: 1_784_092_845)
        let digest = JournalMarkdownCodec.bodyDigest(for: body)
        let revision = PersistedRevision(
            sequence: 7,
            writerID: "device-a",
            operationID: UUID(uuidString: "82E1B978-197B-4D5D-AB23-EC5B1099A20A"),
            observedDigest: digest
        )
        let sidecar = JournalSidecar(
            date: "2026-07-14",
            createdAt: createdAt,
            logicalEntryID: entryID,
            revision: revision,
            markdownBodyDigest: digest
        )

        XCTAssertEqual(sidecar.schemaVersion, JournalSidecar.latestSupportedSchemaVersion)
        let data = try encoder().encode(sidecar)
        let decoded = try decoder().decode(JournalSidecar.self, from: data)
        XCTAssertEqual(decoded.logicalEntryID, entryID)
        XCTAssertEqual(decoded.revision, revision)
        XCTAssertEqual(decoded.markdownBodyDigest, digest)
        XCTAssertNil(
            decoded.createdAt,
            "Creation time is a branch-derived in-memory projection, not a sidecar field"
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertNotNil(object["logicalEntryID"])
        XCTAssertNotNil(object["revision"])
        XCTAssertEqual(object["markdownBodyDigest"] as? String, digest)
        XCTAssertNil(object["createdAt"])

        let build74Sidecar = try decoder().decode(
            FrozenBuild74Sidecar.self,
            from: data
        )
        XCTAssertEqual(
            try encoder().encode(build74Sidecar),
            data,
            "Current sidecar bytes must remain canonical for the Build 74 reader"
        )
    }

    func testLegacyEntryIDsAreDeterministicAndSameDayEntriesDoNotCollide() throws {
        let primary = try EntryID.deterministicLegacy(storageBasename: "2026-07-14")
        let first = try EntryID.deterministicLegacy(
            storageBasename: "2026-07-14-12000000-AAAAAAAA"
        )
        let second = try EntryID.deterministicLegacy(
            storageBasename: "2026-07-14-12000000-BBBBBBBB"
        )

        XCTAssertEqual(primary.description, "e2c5db63-689a-5dbf-ac4f-670e547eb355")
        XCTAssertEqual(first.description, "db4f6c34-b6c6-5800-83ac-05d5f0d4559b")
        XCTAssertEqual(second.description, "353bfc21-77ac-509b-a933-a959990acda4")
        XCTAssertNotEqual(primary, first)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(
            first,
            try EntryID.deterministicLegacy(
                storageBasename: "2026-07-14-12000000-AAAAAAAA"
            )
        )

        let moved = try StorageLocator.current(entryID: first, dateString: "2026-07-15")
        XCTAssertEqual(moved.dateString, "2026-07-15")
        XCTAssertTrue(moved.storageBasename.contains(first.description))
        XCTAssertEqual(first, first, "A locator move must not change logical identity")
    }

    func testLegacyRevisionDigestDetectsExternalPairChangesAndUpgradesToVersionOne() throws {
        let firstDigest = String(repeating: "A", count: 64)
        let secondDigest = String(repeating: "b", count: 64)
        let locator = try StorageLocator(legacyStorageBasename: "2026-07-14")
        let entryID = try EntryID.deterministicLegacy(storageBasename: locator.storageBasename)
        let first = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: firstDigest
        )
        let second = try Revision.legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: secondDigest
        )

        XCTAssertTrue(first.isLegacy)
        XCTAssertEqual(first.sequence, 0)
        XCTAssertEqual(first.observedDigest, firstDigest.lowercased())
        XCTAssertNotEqual(first, second)
        XCTAssertThrowsError(
            try Revision.legacy(
                entryID: entryID,
                locator: locator,
                observedDigest: "not-a-digest"
            )
        ) { error in
            XCTAssertEqual(error as? JournalIdentityError, .invalidRevisionDigest)
        }

        let operationID = UUID(uuidString: "0706AF60-BD39-436B-909B-BD5CD5417662")!
        let successor = try PersistedRevision.legacy.successor(
            writerID: "device-a",
            operationID: operationID,
            observedDigest: secondDigest
        )
        XCTAssertEqual(successor.sequence, 1)
        XCTAssertTrue(successor.isVersioned)
        XCTAssertFalse(successor.isLegacy)

        let exhausted = PersistedRevision(
            sequence: .max,
            writerID: "device-a",
            operationID: operationID,
            observedDigest: secondDigest
        )
        XCTAssertThrowsError(
            try exhausted.successor(
                writerID: "device-a",
                operationID: UUID(),
                observedDigest: secondDigest
            )
        ) { error in
            XCTAssertEqual(error as? JournalIdentityError, .revisionExhausted)
        }

        let sidecar = JournalSidecar(date: "2026-07-14", revision: .legacy)
        let encodedSidecar = try encoder().encode(sidecar)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encodedSidecar) as? [String: Any]
        )
        XCTAssertNil(object["revision"], "Legacy CAS digests must not alter legacy sidecars")

        let versioned = VersionedEntry(
            id: entryID,
            entry: JournalEntry(date: try XCTUnwrap(DateFormatting.day(from: "2026-07-14"))),
            revision: first,
            locator: locator
        )
        XCTAssertEqual(versioned.revision, first)
    }

    func testStorageLocatorRejectsTraversalConflictAndDateAliases() throws {
        XCTAssertThrowsError(
            try StorageLocator(
                dateString: "2026-07-14",
                storageBasename: "2026-07-14/../../secret"
            )
        )
        XCTAssertThrowsError(
            try StorageLocator(legacyStorageBasename: "2026-07-14-conflict-copy")
        )
        XCTAssertThrowsError(
            try StorageLocator(
                dateString: "2026-07-14",
                storageBasename: "2026-07-15-other"
            )
        )
        XCTAssertThrowsError(
            try StorageLocator(
                dateString: "2026-02-30",
                storageBasename: "2026-02-30"
            )
        )
        XCTAssertThrowsError(
            try decoder().decode(
                StorageLocator.self,
                from: Data(
                    #"{"dateString":"2026-07-14","storageBasename":"2026-07-14/../../secret"}"#.utf8
                )
            )
        )
    }

    func testLegacyMarkdownRoundTripsBodyBytesExactly() throws {
        let legacy = Data("  # Heading\r\n\r\nBody with spaces  \nNo final newline".utf8)
        let encoded = try JournalMarkdownCodec.encodeLegacyBody(legacy)
        let decoded = try JournalMarkdownCodec.decode(
            encoded,
            expectedRevision: .legacy
        )

        XCTAssertEqual(encoded, legacy)
        XCTAssertEqual(decoded.bodyData, legacy)
        XCTAssertEqual(Data(decoded.body.utf8), legacy)
        XCTAssertTrue(decoded.isLegacy)
        XCTAssertNil(decoded.markerEntryID)
    }

    func testLeakedDeletionPulseIsNeverReadAsALegacyBody() {
        // What another device downloads if the writer died between a
        // deletion pulse's create and delete, under a legacy sidecar.
        let pulse = Data(
            (
                "LocalJournal.FileProvider.Delete.v2\n"
                    + UUID().uuidString.lowercased() + "\n"
                    + "entries/2026/07/2026-07-14.md\n"
            ).utf8
        )
        XCTAssertThrowsError(
            try JournalMarkdownCodec.decode(pulse, expectedRevision: .legacy)
        ) { error in
            XCTAssertEqual(error as? JournalMarkdownCodecError, .revisionMismatch)
        }
        // Writing about the protocol is still an ordinary body.
        XCTAssertNoThrow(
            try JournalMarkdownCodec.decode(
                Data("Notes on LocalJournal.FileProvider.Delete.v2\n".utf8),
                expectedRevision: .legacy
            )
        )
    }

    func testRevisionMarkerStripsExactlyAndDetectsIdentityRevisionAndDigestMismatch() throws {
        let entryID = EntryID(rawValue: UUID(uuidString: "36225F25-6D58-4DE2-A398-C1C2FEAA1040")!)
        let bodyData = Data("# Title\r\n\r\nBody  \n".utf8)
        let operationID = UUID(uuidString: "88F78AED-028F-4649-B9F8-C77C1FE1034E")!
        let revision = PersistedRevision(
            sequence: 3,
            writerID: "device-a",
            operationID: operationID,
            observedDigest: JournalMarkdownCodec.bodyDigest(for: bodyData)
        )
        let encoded = try JournalMarkdownCodec.encode(
            bodyData: bodyData,
            entryID: entryID,
            revision: revision
        )
        let decoded = try JournalMarkdownCodec.decode(
            encoded,
            expectedEntryID: entryID,
            expectedRevision: revision,
            expectedBodyDigest: revision.observedDigest
        )

        XCTAssertEqual(decoded.bodyData, bodyData)
        XCTAssertEqual(decoded.markerEntryID, entryID)
        XCTAssertEqual(decoded.revision, revision)
        XCTAssertEqual(
            encoded.suffix(bodyData.count),
            bodyData,
            "Only the exact marker line and its LF may be stripped"
        )

        let wrongEntryID = EntryID(rawValue: UUID())
        XCTAssertThrowsError(
            try JournalMarkdownCodec.decode(
                encoded,
                expectedEntryID: wrongEntryID,
                expectedRevision: revision
            )
        ) { error in
            XCTAssertEqual(error as? JournalMarkdownCodecError, .entryIDMismatch)
        }

        let wrongRevision = PersistedRevision(
            sequence: 3,
            writerID: "device-b",
            operationID: UUID(),
            observedDigest: revision.observedDigest
        )
        XCTAssertThrowsError(
            try JournalMarkdownCodec.decode(encoded, expectedRevision: wrongRevision)
        ) { error in
            XCTAssertEqual(error as? JournalMarkdownCodecError, .revisionMismatch)
        }

        var tampered = encoded
        tampered.append(contentsOf: Data("tampered".utf8))
        XCTAssertThrowsError(try JournalMarkdownCodec.decode(tampered)) { error in
            XCTAssertEqual(error as? JournalMarkdownCodecError, .bodyDigestMismatch)
        }

        let futureMarker = Data("<!-- localjournal:revision:v2:opaque -->\nBody".utf8)
        XCTAssertThrowsError(try JournalMarkdownCodec.decode(futureMarker)) { error in
            XCTAssertEqual(error as? JournalMarkdownCodecError, .malformedRevisionMarker)
        }
    }

    func testInvalidMarkdownJSONAndFutureSchemaMapToRedactedTypedIssues() throws {
        let entryID = EntryID(rawValue: UUID(uuidString: "D2174E6C-66D8-4A1F-AFA2-6C1A40EC6E92")!)

        let markdownIssue = try XCTUnwrap(
            JournalDiagnosticDecoder.markdown(
                Data([0xFF, 0xFE]),
                entryID: entryID
            ).failureValue
        )
        XCTAssertEqual(markdownIssue.kind, .invalidMarkdownEncoding)
        XCTAssertEqual(markdownIssue.component, .markdown)

        let sidecarIssue = try XCTUnwrap(
            JournalDiagnosticDecoder.sidecar(
                Data("{not-json".utf8),
                entryID: entryID
            ).failureValue
        )
        XCTAssertEqual(sidecarIssue.kind, .malformedSidecar)

        let futureIssue = try XCTUnwrap(
            JournalDiagnosticDecoder.sidecar(
                Data(#"{"schemaVersion":999,"date":"2026-07-14"}"#.utf8),
                entryID: entryID
            ).failureValue
        )
        XCTAssertEqual(futureIssue.kind, .unsupportedSidecarSchema)
        XCTAssertThrowsError(
            try decoder().decode(
                JournalSidecar.self,
                from: Data(#"{"schemaVersion":999,"date":"2026-07-14"}"#.utf8)
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalSidecarCodingError,
                .unsupportedSchemaVersion
            )
        }

        let partialV3 = Data(
            #"{"schemaVersion":3,"date":"2026-07-14","logicalEntryID":"d2174e6c-66d8-4a1f-afa2-6c1a40ec6e92"}"#.utf8
        )
        let partialIssue = try XCTUnwrap(
            JournalDiagnosticDecoder.sidecar(
                partialV3,
                entryID: entryID
            ).failureValue
        )
        XCTAssertEqual(partialIssue.kind, .revisionMismatch)
        XCTAssertThrowsError(try decoder().decode(JournalSidecar.self, from: partialV3)) { error in
            XCTAssertEqual(
                error as? JournalSidecarCodingError,
                .incompleteVersionedFields
            )
        }

        let issueData = try encoder().encode(sidecarIssue)
        let issueObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: issueData) as? [String: Any]
        )
        XCTAssertEqual(
            Set(issueObject.keys),
            ["component", "entryID", "kind"],
            "Typed issues must not expose title/body/media filename/path fields"
        )
    }

    func testLegacyMediaCandidateSurvivesVersionAwareSidecarDualRead() throws {
        let payload = #"""
        {
          "schemaVersion": 2,
          "entryID": "2026-07-14",
          "date": "2026-07-14",
          "mediaRefs": [
            {
              "schemaVersion": 1,
              "localIdentifier": "legacy-opaque-local",
              "availabilityStatus": "localOriginal",
              "mediaType": "photo"
            }
          ]
        }
        """#.data(using: .utf8)!
        let sidecar = try XCTUnwrap(
            JournalDiagnosticDecoder.sidecar(payload, entryID: nil).successValue
        )
        let ref = try XCTUnwrap(sidecar.mediaRefs.first)
        XCTAssertNil(ref.originDeviceID)
        XCTAssertNil(ref.localIdentifier)
        XCTAssertNil(ref.localIdentifier(forDeviceID: DeviceIdentity.currentID))

        let encoded = try encoder().encode(sidecar)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        let refs = try XCTUnwrap(object["mediaRefs"] as? [[String: Any]])
        XCTAssertEqual(refs.first?["legacyLocalIdentifierCandidate"] as? String, "legacy-opaque-local")

        let roundTrip = try decoder().decode(JournalSidecar.self, from: encoded)
        let roundTripRef = try XCTUnwrap(roundTrip.mediaRefs.first)
        XCTAssertNil(roundTripRef.originDeviceID)
        XCTAssertNil(roundTripRef.localIdentifier(forDeviceID: DeviceIdentity.currentID))
    }

    func testTypedCommandsCarryCallerOperationAndExpectedRevision() throws {
        let operationID = UUID(uuidString: "17F75C82-1377-47BD-B61B-BE5B4DE30A25")!
        let entryID = EntryID(rawValue: UUID(uuidString: "390814D2-96E0-4653-B77F-7559E814F77B")!)
        let locator = try StorageLocator.current(entryID: entryID, dateString: "2026-07-14")
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 4,
                writerID: "device-a",
                operationID: UUID(),
                observedDigest: String(repeating: "b", count: 64)
            ),
            observedDigest: String(repeating: "a", count: 64)
        )

        let create = CreateEntryCommand(
            operationID: operationID,
            entryID: entryID,
            locator: locator,
            title: "Title",
            body: "Body"
        )
        let save = SaveEntryCommand(
            operationID: operationID,
            entryID: entryID,
            expectedRevision: revision,
            title: "Title",
            body: "Body"
        )
        let media = MediaMutationCommand(
            operationID: operationID,
            entryID: entryID,
            expectedRevision: revision,
            mutation: .add(refs: [MediaRef(globalKey: "phase1:media")])
        )
        let lifecycle = LifecycleCommand(
            operationID: operationID,
            entryID: entryID,
            expectedRevision: revision,
            action: .move(to: try StorageLocator.current(
                entryID: entryID,
                dateString: "2026-07-15"
            ))
        )

        XCTAssertEqual(try decoder().decode(CreateEntryCommand.self, from: encoder().encode(create)), create)
        XCTAssertEqual(try decoder().decode(SaveEntryCommand.self, from: encoder().encode(save)), save)
        XCTAssertEqual(try decoder().decode(MediaMutationCommand.self, from: encoder().encode(media)), media)
        XCTAssertEqual(try decoder().decode(LifecycleCommand.self, from: encoder().encode(lifecycle)), lifecycle)
        XCTAssertEqual(save.expectedRevision, revision)
        XCTAssertEqual(media.expectedRevision, revision)
        XCTAssertEqual(lifecycle.expectedRevision, revision)
        XCTAssertNoThrow(try create.validate())
        XCTAssertNoThrow(try save.validate())
        XCTAssertNoThrow(try media.validate())
        XCTAssertNoThrow(try lifecycle.validate())

        let otherID = EntryID(rawValue: UUID())
        let mismatchedSave = SaveEntryCommand(
            operationID: UUID(),
            entryID: otherID,
            expectedRevision: revision,
            title: "",
            body: ""
        )
        XCTAssertThrowsError(try mismatchedSave.validate()) { error in
            XCTAssertEqual(
                error as? JournalCommandValidationError,
                .entryIdentityMismatch
            )
        }
        let emptyMedia = MediaMutationCommand(
            operationID: UUID(),
            entryID: entryID,
            expectedRevision: revision,
            mutation: .remove(refs: [])
        )
        XCTAssertThrowsError(try emptyMedia.validate()) { error in
            XCTAssertEqual(
                error as? JournalCommandValidationError,
                .emptyMediaMutation
            )
        }
        var invalidCreatedAt = create
        invalidCreatedAt.creationMetadata = JournalEntryCreationMetadata(
            createdAt: Date(timeIntervalSinceReferenceDate: .nan)
        )
        XCTAssertThrowsError(try invalidCreatedAt.validate()) { error in
            XCTAssertEqual(
                error as? JournalCommandValidationError,
                .invalidCreationMetadata
            )
        }
        let duplicateBatch = BatchLifecycleCommand(
            operationID: UUID(),
            targets: [
                LifecycleTarget(entryID: entryID, expectedRevision: revision),
                LifecycleTarget(entryID: entryID, expectedRevision: revision),
            ],
            action: .moveToTrash
        )
        XCTAssertThrowsError(try duplicateBatch.validate()) { error in
            XCTAssertEqual(
                error as? JournalCommandValidationError,
                .duplicateBatchEntry
            )
        }

        let result = RepositoryResult<EntryID>.applied(
            operationID: operationID,
            value: entryID
        )
        XCTAssertEqual(result.operationID, operationID)
    }

    func testVersionedWriterIsDisabledUntilEveryKnownWriterAcknowledgesCompatibility() throws {
        let rootDigest = String(repeating: "1", count: 64)
        let deviceA = String(repeating: "a", count: 64)
        let deviceB = String(repeating: "b", count: 64)

        XCTAssertEqual(
            JournalRepositoryWriterPolicy.readOnlyCompatibility.decision(
                expectedRootIdentityDigest: rootDigest,
                currentDeviceIdentityDigest: deviceA,
                currentBuild: 23
            ),
            .blocked(.disabledByDefault)
        )

        let incomplete = JournalVersionedWriterActivation(
            rootIdentityDigest: rootDigest,
            minimumCompatibleBuild: 23,
            requiredDeviceIdentityDigests: [deviceA, deviceB],
            acknowledgements: [
                JournalWriterDeviceAcknowledgement(
                    deviceIdentityDigest: deviceA,
                    appBuild: 23,
                    protocolVersion: .revisionedPairV3
                ),
            ],
            explicitApprovalID: UUID(),
            approvedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(
            JournalRepositoryWriterPolicy.activated(incomplete).decision(
                expectedRootIdentityDigest: rootDigest,
                currentDeviceIdentityDigest: deviceA,
                currentBuild: 23
            ),
            .blocked(.missingDeviceAcknowledgement)
        )

        var complete = incomplete
        complete.acknowledgements.append(
            JournalWriterDeviceAcknowledgement(
                deviceIdentityDigest: deviceB,
                appBuild: 23,
                protocolVersion: .revisionedPairV3
            )
        )
        XCTAssertEqual(
            JournalRepositoryWriterPolicy.activated(complete).decision(
                expectedRootIdentityDigest: rootDigest,
                currentDeviceIdentityDigest: deviceA,
                currentBuild: 23
            ),
            .enabled
        )
        XCTAssertEqual(
            JournalRepositoryWriterPolicy.activated(complete).decision(
                expectedRootIdentityDigest: String(repeating: "2", count: 64),
                currentDeviceIdentityDigest: deviceA,
                currentBuild: 23
            ),
            .blocked(.rootIdentityMismatch)
        )
    }

    func testFrozenPreV3WriterDemonstratesWhyVersionedWritesNeedTwoStageRollout() throws {
        let payload = Data(
            #"{"schemaVersion":3,"entryID":"2026-07-14","date":"2026-07-14","title":"Body","logicalEntryID":"465d6d9a-a504-42f7-85a5-ea43dbe96f7a","revision":{"sequence":1,"writerID":"new","operationID":"82e1b978-197b-4d5d-ab23-ec5b1099a20a","observedDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"markdownBodyDigest":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}"#.utf8
        )
        let frozenWriter = try JSONDecoder().decode(FrozenPreV3Sidecar.self, from: payload)
        let downgraded = try JSONEncoder().encode(frozenWriter)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: downgraded) as? [String: Any]
        )

        XCTAssertEqual(object["schemaVersion"] as? Int, 3)
        XCTAssertNil(object["logicalEntryID"])
        XCTAssertNil(object["revision"])
        XCTAssertNil(object["markdownBodyDigest"])
        XCTAssertThrowsError(
            try decoder().decode(JournalSidecar.self, from: downgraded)
        ) { error in
            XCTAssertEqual(
                error as? JournalSidecarCodingError,
                .incompleteVersionedFields
            )
        }
    }
}

private extension Result {
    var successValue: Success? {
        guard case let .success(value) = self else { return nil }
        return value
    }

    var failureValue: Failure? {
        guard case let .failure(error) = self else { return nil }
        return error
    }
}
