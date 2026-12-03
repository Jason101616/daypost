import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1RepositoryReadTests: XCTestCase {
    func testEntryTreeStampsSeeOtherDevicesChangesButNotOwnRefreshedWrites() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entry-tree-stamps-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = JournalStore(rootURL: root, deviceName: "StampTest")
        XCTAssertEqual(store.entryTreeStamps(), JournalEntryTreeStamps())

        let month = root.appendingPathComponent("entries/2026/09", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        let markdown = month.appendingPathComponent("2026-09-01.md")
        let sidecar = month.appendingPathComponent("2026-09-01.json")
        try Data("first".utf8).write(to: markdown)
        try Data("{}".utf8).write(to: sidecar)
        // Temp files and other hidden names are never journal changes.
        try Data("tmp".utf8).write(to: month.appendingPathComponent(".2026-09-01.md.tmp"))
        let baseline = try XCTUnwrap(store.entryTreeStamps())
        XCTAssertEqual(Set(baseline.files.keys), ["2026/09/2026-09-01.md", "2026/09/2026-09-01.json"])
        XCTAssertEqual(store.entryTreeStamps(), baseline)

        // Another device's new entry arrives first as an iCloud placeholder.
        try Data().write(to: month.appendingPathComponent(".2026-09-02.md.icloud"))
        let arrived = try XCTUnwrap(store.entryTreeStamps())
        XCTAssertNotEqual(arrived, baseline)

        // This device's own save, once refreshed, is not a remote change.
        try Data("first, edited here".utf8).write(to: markdown)
        let afterOwnSave = store.entryTreeStamps(baseline, refreshingStorageIDs: ["2026-09-01"])
        try FileManager.default.removeItem(at: month.appendingPathComponent(".2026-09-02.md.icloud"))
        XCTAssertEqual(store.entryTreeStamps(), afterOwnSave)

        // A deletion elsewhere is a change too.
        try FileManager.default.removeItem(at: sidecar)
        XCTAssertNotEqual(store.entryTreeStamps(), afterOwnSave)
    }

    func testTargetedEntryReadAuthenticatesExactPairWithoutRepositoryEnumeration() throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let locator = try StorageLocator(
            legacyStorageBasename: "2026-07-17"
        )
        try fixture.writeLegacyPair(
            locator: locator,
            body: "Materialized independently\n"
        )
        let entriesRoot = fixture.root.appendingPathComponent(
            "entries",
            isDirectory: true
        )
        let persistence = JournalPersistence(
            rootURL: fixture.root,
            fileSystem: FixtureReadFileSystem(deniedDirectory: entriesRoot)
        )

        let entry = try persistence.entry(locator: locator)

        XCTAssertEqual(entry.locator, locator)
        XCTAssertEqual(entry.entry.body, "Materialized independently\n")
        XCTAssertThrowsError(try persistence.snapshot())
    }

    func testReadsLegacyAndVersionedSameDayEntriesIntoActiveAndTrash() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let primary = try StorageLocator(legacyStorageBasename: "2026-07-14")
        let sameDay = try StorageLocator(
            legacyStorageBasename: "2026-07-14-12000000-AAAAAAAA"
        )
        try fixture.writeLegacyPair(locator: primary, body: "Primary body\n")
        try fixture.writeLegacyPair(locator: sameDay, body: "Same-day body\n")

        let versionedID = EntryID(
            rawValue: UUID(uuidString: "045F3CD6-BAB0-423F-9A6B-DB8A604E47F3")!
        )
        let versionedLocator = try StorageLocator.current(
            entryID: versionedID,
            dateString: "2026-07-14"
        )
        let persistedRevision = try fixture.writeVersionedPair(
            locator: versionedLocator,
            logicalID: versionedID,
            body: "Versioned trash body\n",
            sequence: 7,
            isTrashed: true
        )

        let repository: any JournalRepository = FileJournalRepository(rootURL: fixture.root)
        let first = try await repository.snapshot()
        let second = try await repository.snapshot()

        XCTAssertEqual(first.active.count, 2)
        XCTAssertEqual(first.trash.count, 1)
        XCTAssertTrue(first.issues.isEmpty)
        XCTAssertEqual(first, second, "An unchanged pair must produce stable identities and CAS tokens")

        let activeIDs = Set(first.active.map(\.id))
        XCTAssertEqual(
            activeIDs,
            [
                try EntryID.deterministicLegacy(storageBasename: primary.storageBasename),
                try EntryID.deterministicLegacy(storageBasename: sameDay.storageBasename),
            ]
        )
        XCTAssertEqual(Set(first.active.map(\.entry.dateString)), ["2026-07-14"])
        XCTAssertTrue(first.active.allSatisfy { $0.revision.isLegacy })
        XCTAssertTrue(first.active.allSatisfy { $0.revision.observedDigest.count == 64 })

        let trashed = try XCTUnwrap(first.trash.first)
        XCTAssertEqual(trashed.id, versionedID)
        XCTAssertEqual(trashed.locator, versionedLocator)
        XCTAssertEqual(trashed.entry.body, "Versioned trash body\n")
        XCTAssertEqual(trashed.entry.sidecar.revision, persistedRevision)
        XCTAssertEqual(trashed.revision.sequence, persistedRevision.sequence)
        XCTAssertEqual(trashed.revision.writerID, persistedRevision.writerID)
        XCTAssertEqual(trashed.revision.operationID, persistedRevision.operationID)
        XCTAssertNotEqual(
            trashed.revision.observedDigest,
            persistedRevision.observedDigest,
            "The exposed CAS token must cover both raw pair files, not only Markdown body bytes"
        )
        XCTAssertTrue(trashed.revision.isVersioned)

        let lookedUp = try await repository.entry(id: versionedID)
        XCTAssertEqual(lookedUp, trashed)
    }

    func testPerEntryFailuresDoNotHideHealthyEntries() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let healthy = try StorageLocator(legacyStorageBasename: "2026-07-01")
        try fixture.writeLegacyPair(locator: healthy, body: "Healthy body\n")

        let missingMarkdown = try StorageLocator(legacyStorageBasename: "2026-07-02")
        try fixture.writeLegacySidecar(locator: missingMarkdown)

        let missingSidecar = try StorageLocator(legacyStorageBasename: "2026-07-03")
        try fixture.writeMarkdown(Data("Only Markdown\n".utf8), locator: missingSidecar)

        let invalidUTF8 = try StorageLocator(legacyStorageBasename: "2026-07-04")
        try fixture.writeLegacyPair(locator: invalidUTF8, body: "replace me")
        try fixture.writeMarkdown(Data([0xFF, 0xFE, 0xFD]), locator: invalidUTF8)

        let invalidJSON = try StorageLocator(legacyStorageBasename: "2026-07-05")
        try fixture.writeLegacyPair(locator: invalidJSON, body: "Valid Markdown")
        try fixture.writeSidecar(Data("{not-json".utf8), locator: invalidJSON)

        let futureSchema = try StorageLocator(legacyStorageBasename: "2026-07-06")
        try fixture.writeMarkdown(Data("Future schema Markdown".utf8), locator: futureSchema)
        try fixture.writeSidecar(
            Data(#"{"schemaVersion":999,"entryID":"2026-07-06","date":"2026-07-06"}"#.utf8),
            locator: futureSchema
        )

        let partialSchema = try StorageLocator(legacyStorageBasename: "2026-07-07")
        try fixture.writeMarkdown(Data("Partial schema Markdown".utf8), locator: partialSchema)
        try fixture.writeSidecar(
            Data(
                #"{"schemaVersion":3,"entryID":"2026-07-07","date":"2026-07-07","logicalEntryID":"88006c67-cf00-43d8-87da-3a6f24e5ec48"}"#.utf8
            ),
            locator: partialSchema
        )

        let month = fixture.monthDirectory(year: "2026", month: "07")
        try fixture.writeRaw(Data("not canonical".utf8), to: month.appendingPathComponent("private-secret.md"))
        try fixture.writeRaw(Data("{}".utf8), to: month.appendingPathComponent("private-secret.json"))
        try fixture.writeRaw(Data("preserved conflict".utf8), to: month.appendingPathComponent("2026-07-08-conflict-local.md"))
        try fixture.writeRaw(Data("preserved duplicate".utf8), to: month.appendingPathComponent("2026-07-08.json 2.json"))
        try fixture.writeRaw(Data("hidden accessory".utf8), to: month.appendingPathComponent(".notes.md"))

        let snapshot = try await FileJournalRepository(rootURL: fixture.root).snapshot()

        XCTAssertEqual(snapshot.active.map(\.locator), [healthy])
        XCTAssertTrue(snapshot.trash.isEmpty)
        let kinds = Set(snapshot.issues.map(\.kind))
        XCTAssertTrue(kinds.contains(.missingMarkdown))
        XCTAssertTrue(kinds.contains(.missingSidecar))
        XCTAssertTrue(kinds.contains(.invalidMarkdownEncoding))
        XCTAssertTrue(kinds.contains(.malformedSidecar))
        XCTAssertTrue(kinds.contains(.unsupportedSidecarSchema))
        XCTAssertTrue(kinds.contains(.revisionMismatch))
        XCTAssertTrue(kinds.contains(.identityMismatch))

        let identityIssues = snapshot.issues.filter { $0.kind == .identityMismatch }
        XCTAssertEqual(identityIssues.count, 1)
        XCTAssertNotNil(identityIssues.first?.entryID)
    }

    func testDeletionPulseIsNeverReadAsEntryContentOrArchivedAsAnOrphan()
        async throws
    {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }
        let healthy = try StorageLocator(legacyStorageBasename: "2026-07-09")
        try fixture.writeLegacyPair(locator: healthy, body: "Healthy body\n")
        let pulse = JournalDeletionPulse.bytes(
            operationID: UUID(),
            relativePath: "entries/2026/07/2026-07-10.md"
        )
        // Another device was killed between writing and removing the pulse;
        // this device still has the old legacy sidecar.
        let beingDeleted = try StorageLocator(legacyStorageBasename: "2026-07-10")
        try fixture.writeLegacyPair(locator: beingDeleted, body: "Old body\n")
        try fixture.writeMarkdown(pulse, locator: beingDeleted)
        // Or the pulse arrived alone.
        let loneHalf = try StorageLocator(legacyStorageBasename: "2026-07-11")
        try fixture.writeMarkdown(pulse, locator: loneHalf)

        let snapshot = try await FileJournalRepository(rootURL: fixture.root).snapshot()
        XCTAssertEqual(snapshot.active.map(\.locator), [healthy])
        XCTAssertFalse(snapshot.active.contains { $0.entry.body.contains("Delete.v2") })
        XCTAssertTrue(snapshot.issues.contains { $0.kind == .temporarilyUnavailable })

        let scan = try JournalCanonicalDiagnosticScanner(rootURL: fixture.root).scan()
        XCTAssertEqual(scan.artifacts.count, 1)
        XCTAssertEqual(scan.artifacts.first?.state, .blocked)
        XCTAssertTrue(scan.materials.isEmpty)
    }

    func testRevisionIdentityAndDigestMismatchesAreRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let healthy = try StorageLocator(legacyStorageBasename: "2026-08-01")
        try fixture.writeLegacyPair(locator: healthy, body: "Healthy\n")

        let revisionMismatchID = EntryID(rawValue: UUID())
        let revisionMismatchLocator = try StorageLocator.current(
            entryID: revisionMismatchID,
            dateString: "2026-08-02"
        )
        let originalRevision = try fixture.writeVersionedPair(
            locator: revisionMismatchLocator,
            logicalID: revisionMismatchID,
            body: "Revision mismatch\n",
            sequence: 2
        )
        let conflictingRevision = PersistedRevision(
            sequence: originalRevision.sequence + 1,
            writerID: "other-test-writer",
            operationID: UUID(),
            observedDigest: originalRevision.observedDigest
        )
        try fixture.writeVersionedSidecar(
            locator: revisionMismatchLocator,
            logicalID: revisionMismatchID,
            revision: conflictingRevision
        )

        let markerIdentityID = EntryID(rawValue: UUID())
        let markerIdentityLocator = try StorageLocator.current(
            entryID: markerIdentityID,
            dateString: "2026-08-03"
        )
        let markerIdentityRevision = try fixture.writeVersionedPair(
            locator: markerIdentityLocator,
            logicalID: markerIdentityID,
            body: "Wrong marker identity\n",
            sequence: 3
        )
        let wrongMarkerID = EntryID(rawValue: UUID())
        try fixture.writeMarkdown(
            JournalMarkdownCodec.encode(
                body: "Wrong marker identity\n",
                entryID: wrongMarkerID,
                revision: markerIdentityRevision
            ),
            locator: markerIdentityLocator
        )

        let tamperedID = EntryID(rawValue: UUID())
        let tamperedLocator = try StorageLocator.current(
            entryID: tamperedID,
            dateString: "2026-08-04"
        )
        _ = try fixture.writeVersionedPair(
            locator: tamperedLocator,
            logicalID: tamperedID,
            body: "Original body\n",
            sequence: 4
        )
        var tamperedMarkdown = try Data(contentsOf: fixture.markdownURL(for: tamperedLocator))
        tamperedMarkdown.append(Data("tamper".utf8))
        try fixture.writeMarkdown(tamperedMarkdown, locator: tamperedLocator)

        let storageMismatch = try StorageLocator(legacyStorageBasename: "2026-08-05")
        try fixture.writeLegacyPair(locator: storageMismatch, body: "Storage mismatch")
        try fixture.writeLegacySidecar(
            locator: storageMismatch,
            persistedEntryID: "2026-08-05-other"
        )

        let snapshot = try await FileJournalRepository(rootURL: fixture.root).snapshot()

        XCTAssertEqual(snapshot.active.map(\.locator), [healthy])
        XCTAssertGreaterThanOrEqual(
            snapshot.issues.filter { $0.kind == .revisionMismatch }.count,
            2
        )
        XCTAssertGreaterThanOrEqual(
            snapshot.issues.filter { $0.kind == .identityMismatch }.count,
            2
        )
    }

    func testDuplicateLogicalAndPhysicalCandidatesAreRejected() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let physical = try StorageLocator(legacyStorageBasename: "2026-09-01")
        try fixture.writeLegacyPair(locator: physical, body: "Physical candidate\n")

        let duplicateLogicalID = EntryID(rawValue: UUID())
        let first = try StorageLocator.current(
            entryID: EntryID(rawValue: UUID()),
            dateString: "2026-09-02"
        )
        let second = try StorageLocator.current(
            entryID: EntryID(rawValue: UUID()),
            dateString: "2026-09-03"
        )
        _ = try fixture.writeVersionedPair(
            locator: first,
            logicalID: duplicateLogicalID,
            body: "First duplicate\n",
            sequence: 1
        )
        _ = try fixture.writeVersionedPair(
            locator: second,
            logicalID: duplicateLogicalID,
            body: "Second duplicate\n",
            sequence: 2
        )
        let conflictDirectory = fixture.monthDirectory(year: "2026", month: "09")
        try fixture.writeRaw(
            Data("preserved conflict".utf8),
            to: conflictDirectory.appendingPathComponent(
                "2026-09-04-conflict-device.md"
            )
        )
        try fixture.writeRaw(
            Data("{}".utf8),
            to: conflictDirectory.appendingPathComponent(
                "2026-09-04-conflict-device.json"
            )
        )
        try fixture.writeRaw(
            Data("preserved duplicate".utf8),
            to: conflictDirectory.appendingPathComponent("2026-09-05 2.md")
        )
        try FileManager.default.createDirectory(
            at: fixture.root
                .appendingPathComponent("entries", isDirectory: true)
                .appendingPathComponent("unexpected", isDirectory: true),
            withIntermediateDirectories: true
        )

        let ordinary = try await FileJournalRepository(rootURL: fixture.root).snapshot()
        XCTAssertEqual(ordinary.active.map(\.locator), [physical])
        XCTAssertEqual(
            ordinary.issues.filter { $0.kind == .duplicateLogicalEntryID }.count,
            1
        )
        XCTAssertEqual(
            ordinary.issues.filter { $0.kind == .conflictCopyDetected }.count,
            2,
            "Conflict drafts and numbered iCloud copies must be preserved and surfaced"
        )
        XCTAssertEqual(
            ordinary.issues.filter { $0.kind == .unrecognizedJournalData }.count,
            1
        )

        let duplicateFileSystem = FixtureReadFileSystem(
            duplicateDirectory: fixture.monthDirectory(year: "2026", month: "09"),
            duplicateFileNames: [
                "\(physical.storageBasename).md",
                "\(physical.storageBasename).json",
            ]
        )
        let duplicateSnapshot = try await FileJournalRepository(
            rootURL: fixture.root,
            fileSystem: duplicateFileSystem
        ).snapshot()
        XCTAssertTrue(duplicateSnapshot.active.isEmpty)
        XCTAssertEqual(
            duplicateSnapshot.issues.filter { $0.kind == .duplicateLogicalEntryID }.count,
            2,
            "Logical collisions and duplicate physical components must both fail closed"
        )
    }

    func testCorruptOrStaleIndexesAreIgnoredAndReadHasNoSideEffects() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let healthy = try StorageLocator(legacyStorageBasename: "2026-10-01")
        try fixture.writeLegacyPair(
            locator: healthy,
            body: "TOP-SECRET-BODY\n",
            title: "TOP-SECRET-TITLE"
        )
        try fixture.writeRaw(
            Data("{broken-index".utf8),
            to: fixture.root.appendingPathComponent("entries-index.json")
        )
        try fixture.writeRaw(
            Data(#"{"dates":[]}"#.utf8),
            to: fixture.root.appendingPathComponent("trashed-entries-index.json")
        )

        let before = try TreeSnapshot.capture(root: fixture.root)
        let snapshot = try await FileJournalRepository(rootURL: fixture.root).snapshot()
        let after = try TreeSnapshot.capture(root: fixture.root)

        XCTAssertEqual(snapshot.active.map(\.locator), [healthy])
        XCTAssertTrue(snapshot.trash.isEmpty)
        XCTAssertTrue(snapshot.issues.contains { $0.kind == .corruptIndex })
        XCTAssertEqual(
            after,
            before,
            "Repository reads must not repair indexes or change names, bytes, or mtimes"
        )

        let encodedIssues = try JSONEncoder().encode(snapshot.issues)
        let issueText = try XCTUnwrap(String(data: encodedIssues, encoding: .utf8))
        for secret in [
            "TOP-SECRET-BODY",
            "TOP-SECRET-TITLE",
            fixture.root.path,
            healthy.storageBasename,
        ] {
            XCTAssertFalse(issueText.contains(secret), "Issue payload leaked private journal data")
        }
    }

    func testCASRevisionChangesWhenRawPairBytesChange() async throws {
        let fixture = try RepositoryFixture()
        defer { fixture.remove() }

        let legacy = try StorageLocator(legacyStorageBasename: "2026-11-01")
        try fixture.writeLegacyPair(locator: legacy, body: "Legacy body\n")

        let versionedID = EntryID(rawValue: UUID())
        let versioned = try StorageLocator.current(
            entryID: versionedID,
            dateString: "2026-11-02"
        )
        _ = try fixture.writeVersionedPair(
            locator: versioned,
            logicalID: versionedID,
            body: "Versioned body\n",
            sequence: 5
        )

        let repository = FileJournalRepository(rootURL: fixture.root)
        let initial = try await repository.snapshot()
        let initialLegacy = try XCTUnwrap(initial.active.first { $0.locator == legacy })
        let initialVersioned = try XCTUnwrap(initial.active.first { $0.locator == versioned })

        var legacySidecar = try Data(contentsOf: fixture.sidecarURL(for: legacy))
        legacySidecar.append(0x20)
        try fixture.writeSidecar(legacySidecar, locator: legacy)
        let afterLegacySidecar = try await repository.snapshot()
        let sidecarChangedLegacy = try XCTUnwrap(
            afterLegacySidecar.active.first { $0.locator == legacy }
        )
        let unchangedVersioned = try XCTUnwrap(
            afterLegacySidecar.active.first { $0.locator == versioned }
        )
        XCTAssertNotEqual(sidecarChangedLegacy.revision, initialLegacy.revision)
        XCTAssertEqual(unchangedVersioned.revision, initialVersioned.revision)

        var legacyMarkdown = try Data(contentsOf: fixture.markdownURL(for: legacy))
        legacyMarkdown.append(0x0A)
        try fixture.writeMarkdown(legacyMarkdown, locator: legacy)
        let afterLegacyMarkdown = try await repository.snapshot()
        let markdownChangedLegacy = try XCTUnwrap(
            afterLegacyMarkdown.active.first { $0.locator == legacy }
        )
        XCTAssertNotEqual(markdownChangedLegacy.revision, sidecarChangedLegacy.revision)

        var versionedSidecar = try Data(contentsOf: fixture.sidecarURL(for: versioned))
        versionedSidecar.append(0x20)
        try fixture.writeSidecar(versionedSidecar, locator: versioned)
        let afterVersionedSidecar = try await repository.snapshot()
        let changedVersioned = try XCTUnwrap(
            afterVersionedSidecar.active.first { $0.locator == versioned }
        )
        XCTAssertNotEqual(changedVersioned.revision, initialVersioned.revision)
        XCTAssertEqual(changedVersioned.revision.sequence, initialVersioned.revision.sequence)
        XCTAssertEqual(changedVersioned.revision.operationID, initialVersioned.revision.operationID)
    }

    func testOnlyRootLevelUnavailabilityFailsWholeSnapshot() async throws {
        let emptyFixture = try RepositoryFixture()
        defer { emptyFixture.remove() }
        let empty = try await FileJournalRepository(rootURL: emptyFixture.root).snapshot()
        XCTAssertEqual(empty, JournalSnapshot(active: [], trash: [], issues: []))

        let missingRoot = emptyFixture.root.appendingPathComponent("missing-root")
        do {
            _ = try await FileJournalRepository(rootURL: missingRoot).snapshot()
            XCTFail("A missing root must fail the whole snapshot")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryError, .rootUnavailable)
        }

        let nestedFixture = try RepositoryFixture()
        defer { nestedFixture.remove() }
        let healthy = try StorageLocator(legacyStorageBasename: "2026-12-01")
        try nestedFixture.writeLegacyPair(locator: healthy, body: "Healthy\n")
        let deniedMonth = nestedFixture.monthDirectory(year: "2026", month: "11")
        try FileManager.default.createDirectory(
            at: deniedMonth,
            withIntermediateDirectories: true
        )
        let nestedDeniedFileSystem = FixtureReadFileSystem(deniedDirectory: deniedMonth)
        let partial = try await FileJournalRepository(
            rootURL: nestedFixture.root,
            fileSystem: nestedDeniedFileSystem
        ).snapshot()
        XCTAssertEqual(partial.active.map(\.locator), [healthy])
        XCTAssertTrue(partial.issues.contains { $0.kind == .permissionDenied })

        let rootDeniedFileSystem = FixtureReadFileSystem(deniedDirectory: nestedFixture.root)
        do {
            _ = try await FileJournalRepository(
                rootURL: nestedFixture.root,
                fileSystem: rootDeniedFileSystem
            ).snapshot()
            XCTFail("An unreadable root must fail the whole snapshot")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryError, .rootUnavailable)
        }

        let absentID = EntryID(rawValue: UUID())
        do {
            _ = try await FileJournalRepository(rootURL: nestedFixture.root).entry(id: absentID)
            XCTFail("A missing logical entry must not return a fabricated value")
        } catch {
            XCTAssertEqual(error as? JournalRepositoryError, .entryNotFound(absentID))
        }
    }
}

private struct RepositoryFixture {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalRepositoryRead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func monthDirectory(year: String, month: String) -> URL {
        root.appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(year, isDirectory: true)
            .appendingPathComponent(month, isDirectory: true)
    }

    func monthDirectory(for locator: StorageLocator) -> URL {
        let parts = locator.dateString.split(separator: "-")
        return monthDirectory(year: String(parts[0]), month: String(parts[1]))
    }

    func markdownURL(for locator: StorageLocator) -> URL {
        monthDirectory(for: locator)
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("md")
    }

    func sidecarURL(for locator: StorageLocator) -> URL {
        monthDirectory(for: locator)
            .appendingPathComponent(locator.storageBasename)
            .appendingPathExtension("json")
    }

    func writeLegacyPair(
        locator: StorageLocator,
        body: String,
        title: String = "",
        isTrashed: Bool = false
    ) throws {
        try writeMarkdown(Data(body.utf8), locator: locator)
        try writeLegacySidecar(
            locator: locator,
            persistedEntryID: locator.storageBasename,
            title: title,
            isTrashed: isTrashed
        )
    }

    func writeLegacySidecar(
        locator: StorageLocator,
        persistedEntryID: String? = nil,
        title: String = "",
        isTrashed: Bool = false
    ) throws {
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: persistedEntryID ?? locator.storageBasename,
            date: locator.dateString,
            title: title,
            isTrashed: isTrashed,
            lastEditedDevice: "test-device",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try writeSidecar(try jsonEncoder().encode(sidecar), locator: locator)
    }

    @discardableResult
    func writeVersionedPair(
        locator: StorageLocator,
        logicalID: EntryID,
        body: String,
        sequence: UInt64,
        isTrashed: Bool = false
    ) throws -> PersistedRevision {
        let revision = PersistedRevision(
            sequence: sequence,
            writerID: "test-writer",
            operationID: UUID(),
            observedDigest: JournalMarkdownCodec.bodyDigest(for: body)
        )
        try writeMarkdown(
            JournalMarkdownCodec.encode(
                body: body,
                entryID: logicalID,
                revision: revision
            ),
            locator: locator
        )
        try writeVersionedSidecar(
            locator: locator,
            logicalID: logicalID,
            revision: revision,
            isTrashed: isTrashed
        )
        return revision
    }

    func writeVersionedSidecar(
        locator: StorageLocator,
        logicalID: EntryID,
        revision: PersistedRevision,
        isTrashed: Bool = false
    ) throws {
        let sidecar = JournalSidecar(
            schemaVersion: JournalSidecar.latestSupportedSchemaVersion,
            entryID: locator.storageBasename,
            date: locator.dateString,
            isTrashed: isTrashed,
            lastEditedDevice: "test-device",
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            logicalEntryID: logicalID,
            revision: revision,
            markdownBodyDigest: revision.observedDigest
        )
        try writeSidecar(try jsonEncoder().encode(sidecar), locator: locator)
    }

    func writeMarkdown(_ data: Data, locator: StorageLocator) throws {
        try writeRaw(data, to: markdownURL(for: locator))
    }

    func writeSidecar(_ data: Data, locator: StorageLocator) throws {
        try writeRaw(data, to: sidecarURL(for: locator))
    }

    func writeRaw(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    private func jsonEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private struct FixtureReadFileSystem: JournalFileSystem, Sendable {
    let duplicateDirectory: URL?
    let duplicateFileNames: Set<String>
    let deniedDirectory: URL?
    private let base = POSIXJournalFileSystem()

    init(
        duplicateDirectory: URL? = nil,
        duplicateFileNames: Set<String> = [],
        deniedDirectory: URL? = nil
    ) {
        self.duplicateDirectory = duplicateDirectory?.standardizedFileURL
        self.duplicateFileNames = duplicateFileNames
        self.deniedDirectory = deniedDirectory?.standardizedFileURL
    }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }

    func createDirectory(at url: URL) throws {
        try base.createDirectory(at: url)
    }

    func contentsOfDirectory(at url: URL) throws -> [URL] {
        let standardizedURL = url.standardizedFileURL
        if standardizedURL == deniedDirectory {
            throw JournalFileSystemError.posix(
                operation: "test enumeration",
                path: "<redacted>",
                code: EACCES
            )
        }
        var contents = try base.contentsOfDirectory(at: url)
        if standardizedURL == duplicateDirectory {
            for candidate in contents where duplicateFileNames.contains(candidate.lastPathComponent) {
                contents.append(
                    candidate.deletingPathExtension()
                        .appendingPathExtension(candidate.pathExtension.uppercased())
                )
            }
        }
        return contents
    }

    func readRegularFile(at url: URL) throws -> Data {
        try base.readRegularFile(at: url)
    }

    func writeNewRegularFile(_ data: Data, to url: URL) throws {
        try base.writeNewRegularFile(data, to: url)
    }

    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try base.moveReplacingRegularFile(at: sourceURL, to: destinationURL)
    }

    func removeRegularFile(at url: URL) throws {
        try base.removeRegularFile(at: url)
    }

    func removeEmptyDirectory(at url: URL) throws {
        try base.removeEmptyDirectory(at: url)
    }

    func synchronizeRegularFile(at url: URL) throws {
        try base.synchronizeRegularFile(at: url)
    }

    func synchronizeDirectory(at url: URL) throws {
        try base.synchronizeDirectory(at: url)
    }

    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }
}

private struct TreeSnapshot: Equatable {
    struct Record: Equatable {
        var relativePath: String
        var fileType: FileAttributeType
        var modificationDate: Date?
        var bytes: Data?
    }

    var records: [Record]

    static func capture(root: URL) throws -> TreeSnapshot {
        let manager = FileManager.default
        var urls = [root]
        if let enumerator = manager.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: []
        ) {
            for case let url as URL in enumerator {
                urls.append(url)
            }
        }

        let records = try urls.map { url -> Record in
            let attributes = try manager.attributesOfItem(atPath: url.path)
            let type = try XCTUnwrap(attributes[.type] as? FileAttributeType)
            let relativePath: String
            if url == root {
                relativePath = "."
            } else {
                relativePath = String(url.path.dropFirst(root.path.count + 1))
            }
            return Record(
                relativePath: relativePath,
                fileType: type,
                modificationDate: attributes[.modificationDate] as? Date,
                bytes: type == .typeRegular ? try Data(contentsOf: url) : nil
            )
        }
        return TreeSnapshot(records: records.sorted { $0.relativePath < $1.relativePath })
    }
}
