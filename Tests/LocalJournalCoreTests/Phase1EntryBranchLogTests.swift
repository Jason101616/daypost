import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1EntryBranchLogTests: XCTestCase {
    func testDeterministicBaselineCanonicalRoundTripAcrossIndependentImports() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let id = try EntryID("11111111-1111-4111-8111-111111111111")
        let firstImport = try makeEntry(entryID: id, body: "Original / 正文")
        let secondImport = try makeEntry(entryID: id, body: "Original / 正文")

        let first = try JournalEntryBranchEvent.deterministicBaseline(for: firstImport)
        let second = try JournalEntryBranchEvent.deterministicBaseline(for: secondImport)
        XCTAssertEqual(
            first.selfHash,
            "48c3ae329d9fb7562ddfb9cccdb5f6453942ba6787c216ba4b4ace0b6db786a2"
        )
        XCTAssertEqual(first.selfHash, second.selfHash)
        XCTAssertEqual(first.operationID, second.operationID)
        XCTAssertEqual(try first.canonicalJSONData(), try second.canonicalJSONData())

        XCTAssertEqual(try fixture.log.append(first), .appended)
        let loaded = try fixture.log.load()
        XCTAssertEqual(loaded.events, [first])
        XCTAssertEqual(loaded.heads.map(\.eventHash), [first.selfHash])
        XCTAssertTrue(loaded.conflicts.isEmpty)
    }

    func testMigrationBaselinePreservesExactPersistedSidecarBytes() throws {
        let entry = try makeEntry(body: "Imported body")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let persistedBytes = try encoder.encode(entry.entry.sidecar)

        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: entry,
            canonicalSidecarJSON: persistedBytes
        )
        guard case .snapshot(let content) = event.payload else {
            return XCTFail("Baseline did not contain a snapshot")
        }
        XCTAssertEqual(content.canonicalSidecarJSON, persistedBytes)
        XCTAssertEqual(
            try content.reconstructedVersionedEntry(entryID: entry.id),
            entry
        )
    }

    func testLegacyMediaBaselineCompatibilityKeepsOriginalRevisionExact() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let actualRef = try decoder.decode(
            MediaRef.self,
            from: Data(#"""
            {
              "schemaVersion": 2,
              "globalKey": "test:legacy-baseline",
              "localIdentifier": "legacy-top-level",
              "creationDate": "2026-06-18T12:00:00Z",
              "mediaType": "photo",
              "filename": "IMG_BASELINE.HEIC",
              "deviceIdentifiers": {
                "originating-mac": {
                  "localIdentifier": "mac-local",
                  "displayName": "Originating Mac",
                  "lastSeenAt": "2026-06-18T12:01:00Z"
                }
              },
              "availabilityByDevice": {}
            }
            """#.utf8)
        )
        let authoritativeRef = try decoder.decode(
            MediaRef.self,
            from: Data(#"""
            {
              "schemaVersion": 3,
              "globalKey": "test:legacy-baseline",
              "localIdentifier": "mac-local",
              "originDeviceID": "originating-mac",
              "legacyLocalIdentifierCandidate": "legacy-top-level",
              "creationDate": "2026-06-18T12:00:00Z",
              "mediaType": "photo",
              "filename": "IMG_BASELINE.HEIC",
              "deviceIdentifiers": {
                "originating-mac": {
                  "localIdentifier": "mac-local",
                  "displayName": "Originating Mac",
                  "lastSeenAt": "2026-06-18T12:01:00Z"
                }
              },
              "availabilityByDevice": {}
            }
            """#.utf8)
        )
        var actual = try makeEntry(body: "Original body")
        var authoritative = actual
        actual.entry.sidecar.mediaRefs = [actualRef]
        authoritative.entry.sidecar.mediaRefs = [authoritativeRef]

        XCTAssertNotEqual(actual, authoritative)
        XCTAssertTrue(
            try actual.isLegacyBaselineEquivalent(to: authoritative)
        )
        authoritative.entry.sidecar.mediaRefs[0].filename = "CHANGED.HEIC"
        XCTAssertFalse(
            try actual.isLegacyBaselineEquivalent(to: authoritative)
        )
    }

    func testTamperedCanonicalEventFailsClosed() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let entry = try makeEntry(body: "OriginalBody")
        let event = try JournalEntryBranchEvent.deterministicBaseline(for: entry)
        XCTAssertEqual(try fixture.log.append(event), .appended)

        let eventURL = fixture.eventURL(for: event)
        var text = try XCTUnwrap(String(data: Data(contentsOf: eventURL), encoding: .utf8))
        text = text.replacingOccurrences(of: "OriginalBody", with: "TamperedBody")
        try Data(text.utf8).write(to: eventURL, options: [])

        XCTAssertThrowsError(try fixture.log.load()) { error in
            guard case JournalEntryBranchLogError.invalidEvent = error else {
                return XCTFail("Unexpected tamper error: \(error)")
            }
        }
    }

    func testSymlinkedEntryNamespaceFailsClosedWithoutWritingOutsideRoot() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalBranchOutside-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: makeEntry()
        )
        let eventsRoot = fixture.root
            .appendingPathComponent(".localjournal", isDirectory: true)
            .appendingPathComponent("entry-branches", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("events", isDirectory: true)
        try FileManager.default.createDirectory(
            at: eventsRoot,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: eventsRoot.appendingPathComponent(event.entryID.description),
            withDestinationURL: outside
        )

        XCTAssertThrowsError(try fixture.log.append(event))
        XCTAssertTrue(
            try FileManager.default.contentsOfDirectory(
                at: outside,
                includingPropertiesForKeys: nil
            ).isEmpty
        )
    }

    func testExactRetryIsIdempotentButSameOperationDifferentPayloadIsRejected() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let entry = try makeEntry(body: "First")
        let baseline = try JournalEntryBranchEvent.deterministicBaseline(for: entry)

        XCTAssertEqual(try fixture.log.append(baseline), .appended)
        XCTAssertEqual(try fixture.log.append(baseline), .alreadyPresent)

        let mismatch = try makeSnapshotEvent(
            entry: makeEntry(entryID: entry.id, body: "Different"),
            operationID: baseline.operationID,
            parents: []
        )
        XCTAssertThrowsError(try fixture.log.append(mismatch)) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .operationPayloadMismatch(baseline.operationID)
            )
        }
        XCTAssertEqual(try fixture.log.load().events, [baseline])
    }

    func testTwoOfflineSuccessorsHaveOrderIndependentHeadsAndConflict() throws {
        let firstFixture = try BranchLogFixture()
        let secondFixture = try BranchLogFixture()
        defer { firstFixture.remove() }
        defer { secondFixture.remove() }
        let entry = try makeEntry(body: "Base")
        let baseline = try JournalEntryBranchEvent.deterministicBaseline(for: entry)
        let editA = try makeSnapshotEvent(
            entry: makeEntry(entryID: entry.id, body: "Offline A", digestByte: "b"),
            operationID: try XCTUnwrap(UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")),
            parents: [baseline.selfHash]
        )
        let editB = try makeSnapshotEvent(
            entry: makeEntry(entryID: entry.id, body: "Offline B", digestByte: "c"),
            operationID: try XCTUnwrap(UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")),
            parents: [baseline.selfHash]
        )

        for event in [baseline, editA, editB] {
            XCTAssertEqual(try firstFixture.log.append(event), .appended)
        }
        for event in [baseline, editB, editA] {
            XCTAssertEqual(try secondFixture.log.append(event), .appended)
        }

        let first = try firstFixture.log.load()
        let second = try secondFixture.log.load()
        XCTAssertEqual(first, second)
        XCTAssertEqual(
            first.heads.map(\.eventHash),
            [editA.selfHash, editB.selfHash].sorted()
        )
        XCTAssertEqual(first.conflicts.count, 1)
    }

    func testConcurrentTombstoneAndEditRemainTwoExplicitHeads() throws {
        let entry = try makeEntry(body: "Base")
        let baseline = try JournalEntryBranchEvent.deterministicBaseline(for: entry)
        let edit = try makeSnapshotEvent(
            entry: makeEntry(entryID: entry.id, body: "Edited", digestByte: "d"),
            operationID: try XCTUnwrap(UUID(uuidString: "dddddddd-dddd-4ddd-8ddd-dddddddddddd")),
            parents: [baseline.selfHash]
        )
        let tombstone = try makeTombstoneEvent(
            entryID: entry.id,
            operationID: try XCTUnwrap(UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")),
            parents: [baseline.selfHash]
        )

        let snapshot = try JournalEntryBranchGraph.validate(
            events: [tombstone, baseline, edit]
        )
        XCTAssertEqual(snapshot.conflicts.count, 1)
        XCTAssertEqual(snapshot.heads.count, 2)
        XCTAssertEqual(snapshot.heads.filter(\.isTombstone).count, 1)
        XCTAssertEqual(snapshot.heads.compactMap(\.content).count, 1)
        XCTAssertThrowsError(
            try snapshot.reconstructedVersionedEntry(for: entry.id)
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .conflictingHeads(entry.id)
            )
        }
    }

    func testMissingParentOnDiskHoldsOnlyThatEntry() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let entry = try makeEntry(body: "Orphan")
        let missing = String(repeating: "9", count: 64)
        let orphan = try makeSnapshotEvent(
            entry: entry,
            operationID: try XCTUnwrap(UUID(uuidString: "99999999-9999-4999-8999-999999999999")),
            parents: [missing]
        )
        try fixture.installRaw(orphan)
        let neighbor = try JournalEntryBranchEvent.deterministicBaseline(
            for: makeEntry(
                entryID: try EntryID("88888888-8888-4888-8888-888888888888"),
                body: "Neighbor"
            )
        )
        XCTAssertEqual(try fixture.log.append(neighbor), .appended)

        // A child delivered before its parent is never used, and it holds
        // only its own entry instead of failing every entry's history.
        let loaded = try fixture.log.load()
        XCTAssertEqual(loaded.events, [neighbor])
        XCTAssertEqual(loaded.pendingDeliveryEntryIDs, [entry.id])

        // The orphan can never validate on its own; appending one fails.
        XCTAssertThrowsError(
            try fixture.log.appendBatch([orphan], validatedAgainst: loaded)
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .missingParent(missing)
            )
        }
    }

    func testHiddenFilesAndInterruptedWritesNeverFailTheWholeHistory()
        throws
    {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let healthy = try makeSnapshotEvent(
            entry: makeEntry(body: "Healthy"),
            operationID: UUID(),
            parents: []
        )
        XCTAssertEqual(try fixture.log.append(healthy), .appended)
        _ = try fixture.log.recordProjectionComplete(events: [healthy])

        let eventsRoot = fixture.eventURL(for: healthy)
            .deletingLastPathComponent().deletingLastPathComponent()
        try Data("finder".utf8).write(
            to: eventsRoot.appendingPathComponent(".DS_Store")
        )
        try Data().write(
            to: fixture.eventURL(for: healthy).deletingLastPathComponent()
                .appendingPathComponent(".placeholder.json.icloud")
        )

        // An interrupted in-place write leaves an empty or cut-short file.
        let interruptedID = try EntryID("77777777-7777-4777-8777-777777777777")
        let interrupted = try makeSnapshotEvent(
            entry: makeEntry(entryID: interruptedID, body: "Interrupted"),
            operationID: UUID(),
            parents: []
        )
        let interruptedURL = fixture.eventURL(for: interrupted)
        try FileManager.default.createDirectory(
            at: interruptedURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let full = try interrupted.canonicalJSONData()
        try full.prefix(full.count / 2).write(to: interruptedURL)

        // A receipt can arrive before its event, or as a conflict copy.
        let receiptsRoot = fixture.root
            .appendingPathComponent(".localjournal/entry-branches/v1/projection-receipts")
        try Data("{}".utf8).write(
            to: receiptsRoot.appendingPathComponent(
                "\(UUID().uuidString.lowercased()).json"
            )
        )
        try Data("{}".utf8).write(
            to: receiptsRoot.appendingPathComponent(
                "\(healthy.operationID.uuidString.lowercased()) 2.json"
            )
        )

        let loaded = try fixture.log.load()
        XCTAssertEqual(loaded.events, [healthy])
        XCTAssertEqual(loaded.projectionReceipts.map(\.operationID), [healthy.operationID])
        XCTAssertEqual(loaded.pendingDeliveryEntryIDs, [interruptedID])

        // Left unreadable long enough, it is an abandoned write and stops
        // holding its entry.
        let later = try JournalEntryBranchLog(
            testingRootURL: fixture.root,
            faultInjector: nil,
            now: {
                Date().addingTimeInterval(
                    JournalEntryBranchLog.abandonedUnreadableEventAge + 60
                )
            }
        )
        XCTAssertTrue(try later.load().pendingDeliveryEntryIDs.isEmpty)
    }

    func testInterruptedReceiptWriteIsFinishedOnRetry() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try makeSnapshotEvent(
            entry: makeEntry(body: "Projected"),
            operationID: UUID(),
            parents: []
        )
        XCTAssertEqual(try fixture.log.append(event), .appended)
        let receipt = try fixture.log.recordProjectionComplete(events: [event])
        let receiptURL = fixture.root.appendingPathComponent(
            ".localjournal/entry-branches/v1/projection-receipts/\(event.operationID.uuidString.lowercased()).json"
        )
        let full = try Data(contentsOf: receiptURL)
        try full.prefix(full.count / 3).write(to: receiptURL)
        XCTAssertTrue(try fixture.log.load().projectionReceipts.isEmpty)

        XCTAssertEqual(
            try fixture.log.recordProjectionComplete(events: [event]),
            receipt
        )
        XCTAssertEqual(try Data(contentsOf: receiptURL), full)
        XCTAssertEqual(try fixture.log.load().projectionReceipts, [receipt])

        try Data("different".utf8).write(to: receiptURL)
        XCTAssertThrowsError(
            try fixture.log.recordProjectionComplete(events: [event])
        )
    }

    func testReconstructionIsIndependentOfLiveJournalProjection() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let original = try makeEntry(body: "Immutable branch body")
        let baseline = try JournalEntryBranchEvent.deterministicBaseline(for: original)
        XCTAssertEqual(try fixture.log.append(baseline), .appended)

        let markdown = fixture.root.appendingPathComponent(
            "\(original.locator.storageBasename).md"
        )
        let sidecar = fixture.root.appendingPathComponent(
            "\(original.locator.storageBasename).json"
        )
        try Data("Live projection changed".utf8).write(to: markdown)
        try Data("{malformed-live-sidecar".utf8).write(to: sidecar)

        let reconstructed = try XCTUnwrap(
            fixture.log.load().reconstructedVersionedEntry(for: original.id)
        )
        XCTAssertEqual(reconstructed, original)
        try FileManager.default.removeItem(at: markdown)
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(
            try fixture.log.load().reconstructedVersionedEntry(for: original.id),
            original
        )
    }

    func testBranchContentUsesExactPersistedISO8601SidecarSemantics() throws {
        var original = try makeEntry(body: "Persisted timestamp precision")
        original.entry.sidecar.updatedAt = Date(
            timeIntervalSince1970: 1_750_000_000.683_444
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let persistedBytes = try encoder.encode(original.entry.sidecar)

        let content = try JournalEntryBranchContent(versionedEntry: original)
        XCTAssertEqual(content.canonicalSidecarJSON, persistedBytes)
        let reconstructed = try content.reconstructedVersionedEntry(
            entryID: original.id
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persistedSidecar = try decoder.decode(
            JournalSidecar.self,
            from: persistedBytes
        )
        XCTAssertEqual(reconstructed.entry.sidecar, persistedSidecar)
        XCTAssertEqual(
            reconstructed.entry.sidecar.updatedAt.timeIntervalSince1970,
            1_750_000_000,
            accuracy: 0.000_001
        )

        let legacyEncoder = JSONEncoder()
        legacyEncoder.dateEncodingStrategy = .deferredToDate
        legacyEncoder.outputFormatting = [.sortedKeys]
        var legacyContent = content
        legacyContent.canonicalSidecarJSON = try legacyEncoder.encode(
            original.entry.sidecar
        )
        let legacyReconstruction = try legacyContent
            .reconstructedVersionedEntry(entryID: original.id)
        XCTAssertEqual(
            legacyReconstruction.entry.sidecar,
            original.entry.sidecar
        )
    }

    func testFaultAfterParentSyncLeavesDurablePrivateEventForExactRetry() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try JournalEntryBranchEvent.deterministicBaseline(
            for: makeEntry(body: "Durable")
        )
        let latch = FaultLatch()
        let faultingLog = try JournalEntryBranchLog(
            testingRootURL: fixture.root
        ) { point in
            if point == .afterParentDirectorySync, latch.takeOnce() {
                throw InjectedFault.afterDurableCommit
            }
        }

        XCTAssertThrowsError(try faultingLog.append(event)) { error in
            XCTAssertEqual(error as? InjectedFault, .afterDurableCommit)
        }
        XCTAssertEqual(try fixture.log.append(event), .alreadyPresent)
        XCTAssertEqual(try fixture.log.load().heads.map(\.eventHash), [event.selfHash])

        var info = stat()
        let result = fixture.eventURL(for: event).withUnsafeFileSystemRepresentation {
            Darwin.lstat($0, &info)
        }
        XCTAssertEqual(result, 0)
        XCTAssertEqual(info.st_mode & mode_t(0o777), mode_t(0o600))
    }

    func testFilenamePayloadMismatchFailsClosed() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try JournalEntryBranchEvent.deterministicBaseline(for: makeEntry())
        XCTAssertEqual(try fixture.log.append(event), .appended)
        let wrongName = try XCTUnwrap(
            UUID(uuidString: "12121212-1212-4212-8212-121212121212")
        )
        let wrongURL = fixture.eventURL(for: event).deletingLastPathComponent()
            .appendingPathComponent("\(wrongName.uuidString.lowercased()).json")
        try FileManager.default.moveItem(at: fixture.eventURL(for: event), to: wrongURL)

        XCTAssertThrowsError(try fixture.log.load()) { error in
            guard case JournalEntryBranchLogError.malformedStorage = error else {
                return XCTFail("Unexpected filename mismatch error: \(error)")
            }
        }
    }

    func testStrayFilesBesideEventsDoNotFailHistory() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try JournalEntryBranchEvent.deterministicBaseline(for: makeEntry())
        XCTAssertEqual(try fixture.log.append(event), .appended)
        let directory = fixture.eventURL(for: event).deletingLastPathComponent()
        let operationName = fixture.eventURL(for: event).deletingPathExtension().lastPathComponent
        // An iCloud conflict copy and an unrelated file next to a real event.
        try Data("{}".utf8).write(to: directory.appendingPathComponent("\(operationName) 2.json"))
        try Data("x".utf8).write(to: directory.appendingPathComponent("notes.txt"))

        XCTAssertEqual(try fixture.log.load().heads.map(\.eventHash), [event.selfHash])
    }

    func testGenericV3MutationWitnessIsRejected() throws {
        var mutation = try makeSnapshotEvent(
            entry: makeEntry(body: "Writer mutation"),
            operationID: UUID(),
            parents: []
        )
        mutation.writerAcknowledgement.protocolVersion = .revisionedPairV3
        mutation.selfHash = try mutation.recomputedSelfHash()

        XCTAssertThrowsError(try mutation.validate()) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .invalidEvent("mutation witness predates authoritative branches")
            )
        }
    }

    func testProjectionMustMatchPayloadBytesAndCannotAddEntryArtifacts() throws {
        let event = try makeSnapshotEvent(
            entry: makeEntry(body: "Bound payload"),
            operationID: UUID(),
            parents: []
        )

        var wrongBytes = event
        var wrongMutations = try XCTUnwrap(wrongBytes.projection).mutations
        let markdownIndex = try XCTUnwrap(
            wrongMutations.firstIndex { $0.relativePath.hasSuffix(".md") }
        )
        wrongMutations[markdownIndex].newData = Data("unbound markdown".utf8)
        wrongBytes.projection = try JournalEntryBranchProjection(
            mutations: wrongMutations
        )
        wrongBytes.selfHash = try wrongBytes.recomputedSelfHash()
        XCTAssertThrowsError(
            try JournalEntryBranchGraph.validate(events: [wrongBytes])
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .invalidEvent("projection entry bytes are not payload-bound")
            )
        }

        var extraArtifact = event
        var extraMutations = try XCTUnwrap(extraArtifact.projection).mutations
        extraMutations.append(
            JournalEntryBranchProjectionMutation(
                relativePath: "entries/2026/07/unrelated.md",
                newData: Data("unrelated".utf8)
            )
        )
        extraArtifact.projection = try JournalEntryBranchProjection(
            mutations: extraMutations
        )
        extraArtifact.selfHash = try extraArtifact.recomputedSelfHash()
        XCTAssertThrowsError(
            try JournalEntryBranchGraph.validate(events: [extraArtifact])
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .invalidEvent("projection entry bytes are not payload-bound")
            )
        }

        var unboundIndex = event
        var indexMutations = try XCTUnwrap(unboundIndex.projection).mutations
        indexMutations.append(
            JournalEntryBranchProjectionMutation(
                relativePath: "entries-index.json",
                newData: Data(#"{"dates":[]}"#.utf8)
            )
        )
        unboundIndex.projection = try JournalEntryBranchProjection(
            mutations: indexMutations
        )
        unboundIndex.selfHash = try unboundIndex.recomputedSelfHash()
        XCTAssertThrowsError(
            try JournalEntryBranchGraph.validate(events: [unboundIndex])
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .invalidEvent("projection mutates an unbound canonical artifact")
            )
        }
    }

    func testProjectionBindsMediaSidecarPersistedByAnotherDevice() throws {
        // A media edit persisted by another device keeps that device's
        // local media fields. They cannot be reproduced here, so validation
        // must bind the stored bytes or every other device fails closed.
        let event = try makeSnapshotEvent(
            entry: makeEntry(body: "Media edited on another device"),
            operationID: UUID(),
            parents: [],
            mediaRefs: [
                MediaRef(
                    globalKey: "test:other-device-media",
                    localIdentifier: "writer-asset/L0/001",
                    creationDate: Date(timeIntervalSince1970: 1_750_000_000),
                    mediaType: .photo,
                    filename: "IMG_OTHER_DEVICE.HEIC",
                    availabilityStatus: .iCloud
                ),
            ],
            sidecarWriterDeviceID: "other-writer-device"
        )
        guard case .snapshot(let content) = event.payload else {
            return XCTFail("Media edit did not contain a snapshot")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertNotEqual(
            try encoder.encode(
                decoder.decode(
                    JournalSidecar.self,
                    from: content.canonicalSidecarJSON
                )
            ),
            content.canonicalSidecarJSON
        )

        let snapshot = try JournalEntryBranchGraph.validate(events: [event])
        XCTAssertEqual(snapshot.heads.map(\.eventHash), [event.selfHash])
        XCTAssertTrue(snapshot.incompleteOperationIDs.isEmpty)

        var tampered = event
        var tamperedContent = content
        tamperedContent.canonicalSidecarJSON = Data(
            String(decoding: content.canonicalSidecarJSON, as: UTF8.self)
                .replacingOccurrences(of: "\"iCloud\"", with: "\"lowRes\"")
                .utf8
        )
        tampered.payload = .snapshot(tamperedContent)
        tampered.selfHash = try tampered.recomputedSelfHash()
        XCTAssertThrowsError(
            try JournalEntryBranchGraph.validate(events: [tampered])
        ) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .invalidEvent("snapshot revision does not bind projection bytes")
            )
        }
    }

    func testIncompleteBatchMakesItsDescendantsIneligible() throws {
        let firstID = try EntryID("31313131-3131-4131-8131-313131313131")
        let secondID = try EntryID("32323232-3232-4232-8232-323232323232")
        let firstBaseline = try JournalEntryBranchEvent.deterministicBaseline(
            for: makeEntry(entryID: firstID, body: "First baseline")
        )
        let secondBaseline = try JournalEntryBranchEvent.deterministicBaseline(
            for: makeEntry(entryID: secondID, body: "Second baseline")
        )
        let batchID = UUID()
        var firstBatch = try makeSnapshotEvent(
            entry: makeEntry(entryID: firstID, body: "First batch"),
            operationID: batchID,
            parents: [firstBaseline.selfHash]
        )
        var secondBatch = try makeSnapshotEvent(
            entry: makeEntry(entryID: secondID, body: "Second batch"),
            operationID: batchID,
            parents: [secondBaseline.selfHash]
        )
        let membership = [firstID, secondID].sorted {
            $0.description < $1.description
        }
        let sharedProjection = try JournalEntryBranchProjection(
            mutations: try XCTUnwrap(firstBatch.projection).mutations
                + (try XCTUnwrap(secondBatch.projection).mutations)
        )
        firstBatch.operationEntryIDs = membership
        firstBatch.projection = sharedProjection
        firstBatch.selfHash = try firstBatch.recomputedSelfHash()
        secondBatch.operationEntryIDs = membership
        secondBatch.projection = sharedProjection
        secondBatch.selfHash = try secondBatch.recomputedSelfHash()
        try firstBatch.validate()
        try secondBatch.validate()

        let childID = UUID()
        let child = try makeSnapshotEvent(
            entry: makeEntry(entryID: firstID, body: "Child of partial batch"),
            operationID: childID,
            parents: [firstBatch.selfHash]
        )
        let snapshot = try JournalEntryBranchGraph.validate(
            events: [firstBaseline, secondBaseline, firstBatch, child]
        )

        XCTAssertEqual(
            Set(snapshot.heads.map(\.eventHash)),
            Set([firstBaseline.selfHash, secondBaseline.selfHash])
        )
        XCTAssertEqual(
            Set(snapshot.incompleteOperationIDs),
            Set([batchID, childID])
        )
    }

    func testBranchEventReadRejectsOversizedSparseArtifactBeforeAllocation() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try JournalEntryBranchEvent.deterministicBaseline(for: makeEntry())
        XCTAssertEqual(try fixture.log.append(event), .appended)
        let eventURL = fixture.eventURL(for: event)
        let descriptor = eventURL.path.withCString {
            Darwin.open($0, O_WRONLY | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { _ = Darwin.close(descriptor) } }
        XCTAssertEqual(
            Darwin.ftruncate(
                descriptor,
                off_t(JournalEntryBranchLog.maximumEventBytes + 1)
            ),
            0
        )

        XCTAssertThrowsError(try fixture.log.load()) { error in
            guard case let JournalFileSystemError.posix(operation, _, code) = error
            else {
                return XCTFail("Expected bounded branch read rejection, got \(error)")
            }
            XCTAssertEqual(operation, "bounded read")
            XCTAssertEqual(code, EFBIG)
        }
    }

    func testOversizedLocalEventIsRejectedBeforeItEntersSharedStorage() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try makeSnapshotEvent(
            entry: makeEntry(
                body: String(
                    repeating: "x",
                    count: JournalEntryBranchLog.maximumEventBytes
                )
            ),
            operationID: UUID(),
            parents: []
        )

        XCTAssertThrowsError(try fixture.log.append(event)) { error in
            XCTAssertEqual(
                error as? JournalEntryBranchLogError,
                .malformedStorage("branch event exceeds size budget")
            )
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: fixture.eventURL(for: event).path)
        )
    }

    func testProjectionReceiptRoundTripsWithExactOperation() throws {
        let fixture = try BranchLogFixture()
        defer { fixture.remove() }
        let event = try makeSnapshotEvent(
            entry: makeEntry(body: "Projected"),
            operationID: UUID(),
            parents: []
        )
        XCTAssertEqual(try fixture.log.append(event), .appended)
        let receipt = try fixture.log.recordProjectionComplete(events: [event])
        let loaded = try fixture.log.load()
        XCTAssertEqual(loaded.projectionReceipts, [receipt])
        XCTAssertEqual(loaded.projectionReceipt(for: event.operationID), receipt)
    }
}

private struct BranchLogFixture {
    let root: URL
    let log: JournalEntryBranchLog

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalEntryBranchLog-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        log = try JournalEntryBranchLog(rootURL: root)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func eventURL(for event: JournalEntryBranchEvent) -> URL {
        root.appendingPathComponent(".localjournal", isDirectory: true)
            .appendingPathComponent("entry-branches", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("events", isDirectory: true)
            .appendingPathComponent(event.entryID.description, isDirectory: true)
            .appendingPathComponent(
                "\(event.operationID.uuidString.lowercased()).json"
            )
    }

    func installRaw(_ event: JournalEntryBranchEvent) throws {
        let destination = eventURL(for: event)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try event.canonicalJSONData().write(to: destination)
    }
}

private enum InjectedFault: Error, Equatable {
    case afterDurableCommit
}

private final class FaultLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var available = true

    func takeOnce() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard available else { return false }
        available = false
        return true
    }
}

private func makeEntry(
    entryID: EntryID = try! EntryID("22222222-2222-4222-8222-222222222222"),
    body: String = "Body",
    digestByte: Character = "a"
) throws -> VersionedEntry {
    let date = "2026-07-11"
    let locator = try StorageLocator.current(entryID: entryID, dateString: date)
    let sidecar = JournalSidecar(
        entryID: locator.storageBasename,
        date: date,
        title: "Fixture title",
        lastEditedDevice: "fixture-device",
        updatedAt: Date(timeIntervalSince1970: 1_750_000_000)
    )
    let entry = JournalEntry(
        date: try XCTUnwrap(DateFormatting.day(from: date)),
        body: body,
        sidecar: sidecar,
        entryID: locator.storageBasename
    )
    return VersionedEntry(
        id: entryID,
        entry: entry,
        revision: try .legacy(
            entryID: entryID,
            locator: locator,
            observedDigest: String(repeating: digestByte, count: 64)
        ),
        locator: locator
    )
}

/// `sidecarWriterDeviceID` reproduces the bytes another device persists for
/// `mediaRefs`: its own device-local media fields stay in the sidecar, while
/// decoding them on this device drops them.
private func makeSnapshotEvent(
    entry: VersionedEntry,
    operationID: UUID,
    parents: [String],
    mediaRefs: [MediaRef] = [],
    sidecarWriterDeviceID: String? = nil
) throws -> JournalEntryBranchEvent {
    var sidecar = entry.entry.sidecar
    sidecar.mediaRefs = mediaRefs.isEmpty ? sidecar.mediaRefs : mediaRefs
    let persistedRevision = PersistedRevision(
        sequence: max(entry.revision.sequence, 0) + 1,
        writerID: "fixture-device",
        operationID: operationID,
        observedDigest: JournalMarkdownCodec.bodyDigest(for: entry.entry.body)
    )
    sidecar.schemaVersion = JournalSidecar.latestSupportedSchemaVersion
    sidecar.logicalEntryID = entry.id
    sidecar.revision = persistedRevision
    sidecar.markdownBodyDigest = persistedRevision.observedDigest
    let markdown = try JournalMarkdownCodec.encode(
        body: entry.entry.body,
        entryID: entry.id,
        revision: persistedRevision
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    var sidecarData = try encoder.encode(sidecar)
    if let sidecarWriterDeviceID {
        sidecarData = Data(
            String(decoding: sidecarData, as: UTF8.self)
                .replacingOccurrences(
                    of: DeviceIdentity.currentID,
                    with: sidecarWriterDeviceID
                )
                .utf8
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        sidecar = try decoder.decode(JournalSidecar.self, from: sidecarData)
    }
    var pairMaterial = Data("LocalJournalPairDigestV1\0".utf8)
    appendTestLength(markdown.count, to: &pairMaterial)
    pairMaterial.append(markdown)
    appendTestLength(sidecarData.count, to: &pairMaterial)
    pairMaterial.append(sidecarData)
    let versioned = VersionedEntry(
        id: entry.id,
        entry: JournalEntry(
            date: entry.entry.date,
            body: entry.entry.body,
            sidecar: sidecar,
            entryID: entry.locator.storageBasename
        ),
        revision: try Revision(
            entryID: entry.id,
            locator: entry.locator,
            persistedRevision: persistedRevision,
            observedDigest: JournalMarkdownCodec.bodyDigest(for: pairMaterial)
        ),
        locator: entry.locator
    )
    let projection = try JournalEntryBranchProjection(
        mutations: [
            JournalEntryBranchProjectionMutation(
                relativePath: testRelativePath(entry.locator, "md"),
                newData: markdown
            ),
            JournalEntryBranchProjectionMutation(
                relativePath: testRelativePath(entry.locator, "json"),
                newData: sidecarData
            ),
        ]
    )
    return try JournalEntryBranchEvent.snapshot(
        operationID: operationID,
        semanticCommandDigest: String(repeating: "f", count: 64),
        entryID: entry.id,
        parentEventHashes: parents,
        authorizationLineage: JournalWriterCapabilityLineage(
            lineageID: String(repeating: "c", count: 64),
            headEventHash: String(repeating: "d", count: 64),
            generation: 2
        ),
        writerAcknowledgement: JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: String(repeating: "e", count: 64),
            appBuild: 200,
            protocolVersion: .branchSnapshotV4
        ),
        projection: projection,
        content: sidecarWriterDeviceID == nil
            ? try JournalEntryBranchContent(versionedEntry: versioned)
            : try JournalEntryBranchContent(
                versionedEntry: versioned,
                canonicalSidecarJSON: sidecarData
            )
    )
}

private func makeTombstoneEvent(
    entryID: EntryID,
    operationID: UUID,
    parents: [String]
) throws -> JournalEntryBranchEvent {
    let deletedLocator = try StorageLocator.current(
        entryID: entryID,
        dateString: "2026-07-11"
    )
    return try JournalEntryBranchEvent.tombstone(
        operationID: operationID,
        semanticCommandDigest: String(repeating: "1", count: 64),
        entryID: entryID,
        parentEventHashes: parents,
        authorizationLineage: JournalWriterCapabilityLineage(
            lineageID: String(repeating: "c", count: 64),
            headEventHash: String(repeating: "d", count: 64),
            generation: 2
        ),
        writerAcknowledgement: JournalWriterDeviceAcknowledgement(
            deviceIdentityDigest: String(repeating: "e", count: 64),
            appBuild: 200,
            protocolVersion: .branchSnapshotV4
        ),
        projection: try JournalEntryBranchProjection(
            mutations: [
                JournalEntryBranchProjectionMutation(
                    relativePath: testRelativePath(deletedLocator, "md"),
                    newData: nil
                ),
                JournalEntryBranchProjectionMutation(
                    relativePath: testRelativePath(deletedLocator, "json"),
                    newData: nil
                ),
            ]
        ),
        deletedLocators: [deletedLocator]
    )
}

private func testRelativePath(
    _ locator: StorageLocator,
    _ pathExtension: String
) -> String {
    let parts = locator.dateString.split(separator: "-")
    return "entries/\(parts[0])/\(parts[1])/\(locator.storageBasename).\(pathExtension)"
}

private func appendTestLength(_ count: Int, to data: inout Data) {
    var value = UInt64(count).bigEndian
    Swift.withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
}
