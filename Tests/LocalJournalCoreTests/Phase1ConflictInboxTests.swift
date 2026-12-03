import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1ConflictInboxTests: XCTestCase {
    func testReadyPairsAggregateByContentAndExposeOnlyValidatedDiffContent() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let sidecar = makeSidecar(
            date: "2026-07-01",
            title: "Recovered title",
            starred: true,
            trashed: false
        )
        let markdown = Data("# Recovered title\n\nRecovered body\n".utf8)
        let sidecarData = try encode(sidecar)
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-01 2",
            markdown: markdown,
            sidecar: sidecarData
        )
        try fixture.writePair(
            collection: "trash",
            stem: "2026-07-01-conflict-device",
            markdown: markdown,
            sidecar: sidecarData
        )
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-02 (3)",
            markdown: Data("# Other\n\nOther body".utf8),
            sidecar: try encode(makeSidecar(date: "2026-07-02", title: "Other"))
        )
        let before = try fixture.regularFileBytes()

        let first = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let second = try JournalConflictInboxScanner(rootURL: fixture.root).scan()

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.artifacts.count, 2)
        XCTAssertEqual(first.artifacts.map(\.logicalDate), ["2026-07-01", "2026-07-02"])
        let aggregated = try XCTUnwrap(first.artifacts.first)
        XCTAssertEqual(aggregated.state, .ready)
        XCTAssertEqual(aggregated.occurrenceCount, 2)
        XCTAssertEqual(aggregated.sources, [.conflictedCopy, .numberedCopy])
        XCTAssertEqual(aggregated.content?.title, "Recovered title")
        XCTAssertEqual(aggregated.content?.body, "Recovered body\n")
        XCTAssertEqual(aggregated.content?.metadata.logicalDate, "2026-07-01")
        XCTAssertEqual(aggregated.content?.metadata.isStarred, true)
        XCTAssertEqual(aggregated.content?.metadata.mediaReferenceCount, 0)
        XCTAssertEqual(aggregated.id.rawValue.count, 64)
        XCTAssertFalse(aggregated.id.rawValue.contains("2026-07-01"))
        XCTAssertEqual(try fixture.regularFileBytes(), before)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.root.appendingPathComponent(".localjournal").path
        ))
    }

    func testSingleComponentsMismatchAndMalformedPayloadsStayBlocked() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        try fixture.write(
            Data("# Lone\n\nSecret lone body".utf8),
            collection: "entries",
            stem: "2026-07-03 2",
            extension: "md"
        )
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-04 2",
            markdown: Data("# Mismatch\n\nSecret mismatch".utf8),
            sidecar: try encode(makeSidecar(date: "2026-07-05", title: "Mismatch"))
        )
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-06-conflicted copy",
            markdown: Data("# Malformed\n\nSecret malformed".utf8),
            sidecar: Data("not-json".utf8)
        )
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-07 9",
            markdown: Data([0xff, 0xfe]),
            sidecar: try encode(makeSidecar(date: "2026-07-07", title: "Bad UTF8"))
        )

        let snapshot = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        XCTAssertEqual(
            Set(snapshot.artifacts.map(\.state)),
            Set([.incompletePair, .pairMismatch, .malformed])
        )
        XCTAssertTrue(snapshot.artifacts.allSatisfy { $0.content == nil })
        XCTAssertEqual(snapshot.artifacts.first { $0.logicalDate == "2026-07-03" }?.state, .incompletePair)
        XCTAssertEqual(snapshot.artifacts.first { $0.logicalDate == "2026-07-04" }?.state, .pairMismatch)
        XCTAssertEqual(snapshot.artifacts.first { $0.logicalDate == "2026-07-06" }?.state, .malformed)
        XCTAssertEqual(snapshot.artifacts.first { $0.logicalDate == "2026-07-07" }?.state, .malformed)
    }

    func testSymlinkHardLinkFIFOAndSymlinkedNamespaceNeverReadOutsideRoot() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let outside = URL(fileURLWithPath: "/tmp/LocalJournalConflictOutside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: outside) }
        let outsideSecret = outside.appendingPathComponent("outside-secret.md")
        try Data("ULTRA-SECRET-OUTSIDE".utf8).write(to: outsideSecret)

        let month = try fixture.month(collection: "entries", date: "2026-08-01")
        let symlinkMD = month.appendingPathComponent("2026-08-01 2.md")
        try FileManager.default.createSymbolicLink(at: symlinkMD, withDestinationURL: outsideSecret)
        try Data(try encode(makeSidecar(date: "2026-08-01", title: "Symlink"))).write(
            to: month.appendingPathComponent("2026-08-01 2.json")
        )

        let hardlinkMD = month.appendingPathComponent("2026-08-02 2.md")
        try FileManager.default.linkItem(at: outsideSecret, to: hardlinkMD)
        try Data(try encode(makeSidecar(date: "2026-08-02", title: "Hardlink"))).write(
            to: month.appendingPathComponent("2026-08-02 2.json")
        )

        let fifo = month.appendingPathComponent("2026-08-03 2.md")
        XCTAssertEqual(
            fifo.path.withCString { mkfifo($0, S_IRUSR | S_IWUSR) },
            0
        )
        try Data(try encode(makeSidecar(date: "2026-08-03", title: "FIFO"))).write(
            to: month.appendingPathComponent("2026-08-03 2.json")
        )

        let outsideYear = outside.appendingPathComponent("year", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideYear, withIntermediateDirectories: false)
        let linkedYear = fixture.root.appendingPathComponent("trash/2027", isDirectory: true)
        try FileManager.default.createDirectory(
            at: linkedYear.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(at: linkedYear, withDestinationURL: outsideYear)

        let snapshot = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        XCTAssertEqual(snapshot.artifacts.count, 3)
        XCTAssertTrue(snapshot.artifacts.allSatisfy { $0.state == .unsafeItem && $0.content == nil })
        XCTAssertTrue(snapshot.issues.contains {
            $0.collection == .trash && $0.kind == .unsafeNamespace
        })
        XCTAssertEqual(try Data(contentsOf: outsideSecret), Data("ULTRA-SECRET-OUTSIDE".utf8))
        XCTAssertFalse(String(describing: snapshot).contains("ULTRA-SECRET-OUTSIDE"))
        XCTAssertFalse(String(describing: snapshot).contains(outside.path))
    }

    func testPermissionAndUnavailableReadsBecomeTypedRedactedStatesWithoutWrites() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        try fixture.writePair(
            collection: "entries",
            stem: "2026-09-01 2",
            markdown: Data("# Permission\n\nCANARY-PERMISSION".utf8),
            sidecar: try encode(makeSidecar(date: "2026-09-01", title: "Permission"))
        )
        try fixture.writePair(
            collection: "entries",
            stem: "2026-09-02 2",
            markdown: Data("# Unavailable\n\nCANARY-UNAVAILABLE".utf8),
            sidecar: try encode(makeSidecar(date: "2026-09-02", title: "Unavailable"))
        )
        let recorder = ReadOnlyFaultFileSystem(
            base: try POSIXJournalFileSystem(rootURL: fixture.root),
            faults: [
                "2026-09-01 2.json": EACCES,
                "2026-09-02 2.md": EAGAIN,
            ]
        )
        let scanner = JournalConflictInboxScanner(
            testingRootURL: fixture.root,
            fileSystem: recorder
        )

        let snapshot = try scanner.scan()
        XCTAssertEqual(snapshot.artifacts.map(\.state), [.permissionDenied, .unavailable])
        XCTAssertTrue(snapshot.artifacts.allSatisfy { $0.content == nil })
        XCTAssertEqual(recorder.mutationCallCount, 0)
        let description = String(describing: snapshot)
        XCTAssertFalse(description.contains("CANARY-PERMISSION"))
        XCTAssertFalse(description.contains("CANARY-UNAVAILABLE"))
        XCTAssertFalse(description.contains(fixture.root.path))
        XCTAssertFalse(description.contains("2026-09-01 2.json"))
    }

    func testInjectedTraversalChildIsRejectedBeforeInspection() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        _ = try fixture.month(collection: "entries", date: "2026-10-01")
        let recorder = TraversalInjectingFileSystem(
            base: try POSIXJournalFileSystem(rootURL: fixture.root)
        )
        let scanner = JournalConflictInboxScanner(
            testingRootURL: fixture.root,
            fileSystem: recorder
        )

        let snapshot = try scanner.scan()
        XCTAssertTrue(snapshot.artifacts.isEmpty)
        XCTAssertTrue(snapshot.issues.contains {
            $0.collection == .entries && $0.kind == .unsafeNamespace
        })
        XCTAssertFalse(String(describing: snapshot).contains(fixture.root.path))
        XCTAssertEqual(recorder.mutationCallCount, 0)
        XCTAssertEqual(recorder.outsideReadCount, 0)
    }

    func testSymlinkRootAndMissingRootReturnContentFreeErrors() throws {
        let outside = URL(fileURLWithPath: "/tmp/LocalJournalConflictRootOutside-\(UUID().uuidString)", isDirectory: true)
        let linkURL = URL(fileURLWithPath: "/tmp/LocalJournalConflictRootLink-\(UUID().uuidString)", isDirectory: true)
        let missing = URL(fileURLWithPath: "/tmp/LocalJournalConflictMissing-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside)
        defer {
            try? FileManager.default.removeItem(at: linkURL)
            try? FileManager.default.removeItem(at: outside)
        }

        XCTAssertThrowsError(try JournalConflictInboxScanner(rootURL: linkURL)) { error in
            XCTAssertEqual(error as? JournalConflictInboxScannerError, .unsafeRoot)
            XCTAssertFalse((error as? LocalizedError)?.errorDescription?.contains(linkURL.path) == true)
        }
        XCTAssertThrowsError(try JournalConflictInboxScanner(rootURL: missing)) { error in
            XCTAssertEqual(error as? JournalConflictInboxScannerError, .rootUnavailable)
            XCTAssertFalse((error as? LocalizedError)?.errorDescription?.contains(missing.path) == true)
        }
    }

    func testReadySnapshotDescriptionsRedactContentPathsAndOpaqueTokens() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let canaryTitle = "PRIVATE-TITLE-CANARY"
        let canaryBody = "PRIVATE-BODY-CANARY"
        try fixture.writePair(
            collection: "entries",
            stem: "2026-11-01 2",
            markdown: Data("# \(canaryTitle)\n\n\(canaryBody)".utf8),
            sidecar: try encode(makeSidecar(date: "2026-11-01", title: canaryTitle))
        )

        let snapshot = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let artifact = try XCTUnwrap(snapshot.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        XCTAssertEqual(snapshot.coverage.isComplete, true)
        XCTAssertEqual(artifact.content?.body, canaryBody)
        XCTAssertEqual(artifact.id.rawValue.count, 64)
        XCTAssertEqual(occurrence.token.rawValue.count, 64)
        XCTAssertEqual(snapshot.generation.rawValue.count, 64)
        for description in [
            String(describing: snapshot),
            String(reflecting: snapshot),
            String(describing: artifact),
            String(reflecting: artifact),
            String(describing: artifact.content),
            String(describing: occurrence.token),
            String(describing: artifact.id),
        ] {
            XCTAssertFalse(description.contains(canaryTitle))
            XCTAssertFalse(description.contains(canaryBody))
            XCTAssertFalse(description.contains(fixture.root.path))
            XCTAssertFalse(description.contains("2026-11-01 2"))
        }
    }

    func testBlockedOccurrencesRemainDistinctAndCarryCollectionScopedTokens() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        try fixture.write(
            Data("# First".utf8),
            collection: "entries",
            stem: "2026-11-02 2",
            extension: "md"
        )
        try fixture.write(
            Data("# Second".utf8),
            collection: "trash",
            stem: "2026-11-02 3",
            extension: "md"
        )

        let scanner = try JournalConflictInboxScanner(rootURL: fixture.root)
        let snapshot = try scanner.scan()
        XCTAssertEqual(snapshot.artifacts.count, 2)
        XCTAssertTrue(snapshot.artifacts.allSatisfy {
            $0.state == .incompletePair && $0.occurrenceCount == 1 && $0.content == nil
        })
        let tokens = snapshot.artifacts.flatMap(\.occurrences).map(\.token)
        XCTAssertEqual(Set(tokens).count, 2)
        XCTAssertEqual(Set(snapshot.artifacts.map(\.id)).count, 2)
        for artifact in snapshot.artifacts {
            let occurrence = try XCTUnwrap(artifact.occurrences.first)
            XCTAssertNotNil(
                scanner.resolveForRemediation(
                    .init(
                        artifactID: artifact.id,
                        occurrenceToken: occurrence.token,
                        scanGeneration: snapshot.generation
                    )
                )
            )
        }
        XCTAssertNil(
            scanner.resolveForRemediation(
                .init(
                    artifactID: snapshot.artifacts[0].id,
                    occurrenceToken: tokens[1],
                    scanGeneration: snapshot.generation
                )
            )
        )
    }

    func testPairingKeyHonorsCaseSensitiveVolumeAndCanonicalUnicode() {
        let composed = "2026-11-03 Caf\u{00e9} 2"
        let decomposed = "2026-11-03 Cafe\u{0301} 2"
        XCTAssertEqual(
            JournalConflictInboxScanner.pairingStem(composed, caseSensitive: true),
            JournalConflictInboxScanner.pairingStem(decomposed, caseSensitive: true)
        )
        XCTAssertNotEqual(
            JournalConflictInboxScanner.pairingStem("Entry 2", caseSensitive: true),
            JournalConflictInboxScanner.pairingStem("entry 2", caseSensitive: true)
        )
        XCTAssertEqual(
            JournalConflictInboxScanner.pairingStem("Entry 2", caseSensitive: false),
            JournalConflictInboxScanner.pairingStem("entry 2", caseSensitive: false)
        )
    }

    func testOversizedAndSparseComponentsAreRejectedBeforeAllocation() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let month = try fixture.month(collection: "entries", date: "2026-11-04")
        let markdown = month.appendingPathComponent("2026-11-04 2.md")
        let descriptor = markdown.path.withCString {
            Darwin.open($0, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(Darwin.ftruncate(descriptor, 32 * 1024 * 1024), 0)
        _ = Darwin.close(descriptor)
        try encode(makeSidecar(date: "2026-11-04", title: "Sparse")).write(
            to: month.appendingPathComponent("2026-11-04 2.json")
        )

        let snapshot = try JournalConflictInboxScanner(
            rootURL: fixture.root,
            maximumComponentBytes: 4_096
        ).scan()
        XCTAssertEqual(snapshot.artifacts.map(\.state), [.tooLarge])
        XCTAssertNil(snapshot.artifacts.first?.content)
    }

    func testPairReplacementDuringScanReturnsChangedStateAndNoContent() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        try fixture.writePair(
            collection: "entries",
            stem: "2026-11-05 2",
            markdown: Data("# Before\n\nBefore".utf8),
            sidecar: try encode(makeSidecar(date: "2026-11-05", title: "Before"))
        )
        let base = try POSIXJournalFileSystem(rootURL: fixture.root)
        let mutating = MutatingReadFileSystem(base: base) { url in
            guard url.pathExtension == "md" else { return }
            try Data("# After\n\nAfter with a different size".utf8).write(to: url)
        }
        let scanner = JournalConflictInboxScanner(
            testingRootURL: fixture.root,
            fileSystem: mutating
        )

        let snapshot = try scanner.scan()
        XCTAssertEqual(snapshot.artifacts.map(\.state), [.changedDuringScan])
        XCTAssertNil(snapshot.artifacts.first?.content)
        XCTAssertEqual(mutating.mutationCallCount, 0)
    }

    func testRemediationSelectionRevalidatesGenerationIdentityAndExactBytes() throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        try fixture.writePair(
            collection: "entries",
            stem: "2026-11-06 2",
            markdown: Data("# Original\n\nOriginal body".utf8),
            sidecar: try encode(makeSidecar(date: "2026-11-06", title: "Original"))
        )
        let scanner = try JournalConflictInboxScanner(rootURL: fixture.root)
        let snapshot = try scanner.scan()
        let artifact = try XCTUnwrap(snapshot.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: snapshot.generation
        )
        XCTAssertNotNil(scanner.resolveForRemediation(selection))

        try fixture.write(
            Data("# Changed\n\nChanged body with different bytes".utf8),
            collection: "entries",
            stem: "2026-11-06 2",
            extension: "md"
        )
        XCTAssertNil(
            scanner.resolveForRemediation(selection),
            "A remediator must not accept a stale UI selection after exact bytes changed"
        )
    }

    func testRootPermissionFailureRemainsTypedAndContentFree() throws {
        let fixture = try ConflictInboxFixture()
        defer {
            _ = fixture.root.path.withCString { Darwin.chmod($0, S_IRWXU) }
            fixture.remove()
        }
        XCTAssertEqual(
            fixture.root.path.withCString { Darwin.chmod($0, 0) },
            0
        )
        XCTAssertThrowsError(try JournalConflictInboxScanner(rootURL: fixture.root)) { error in
            XCTAssertEqual(error as? JournalConflictInboxScannerError, .permissionDenied)
            let description = (error as? LocalizedError)?.errorDescription ?? ""
            XCTAssertFalse(description.contains(fixture.root.path))
        }
    }

    func testImporterCreatesDeterministicMetadataPreservingCopyAndRetainsSource()
        async throws
    {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let pinned = MediaRef(globalKey: "cloud:pinned", filename: "pinned.jpg")
        let hidden = MediaRef(globalKey: "cloud:hidden", filename: "hidden.jpg")
        var sidecar = makeSidecar(
            date: "2026-07-20",
            title: "Recovered",
            starred: true
        )
        sidecar.mediaRefs = [pinned, hidden]
        sidecar.pinnedMedia = [pinned]
        sidecar.hiddenMedia = [hidden]
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-20 2",
            markdown: Data("# Recovered\n\nBody\n".utf8),
            sidecar: try encode(sidecar)
        )
        let sourceBefore = try fixture.regularFileBytes()
        let snapshot = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let artifact = try XCTUnwrap(snapshot.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: snapshot.generation
        )
        let repository = ConflictImportFakeRepository()
        let importer = try JournalConflictCopyImporter(
            rootURL: fixture.root,
            mutationService: JournalRepositoryMutationService(repository: repository)
        )

        guard case .committed(let firstChanges, sourceRetained: true)
                = await importer.importCopy(selection) else {
            return XCTFail("Expected deterministic conflict copy import")
        }
        guard case .committed(let secondChanges, sourceRetained: true)
                = await importer.importCopy(selection) else {
            return XCTFail("Expected idempotent conflict copy retry")
        }
        XCTAssertEqual(firstChanges, secondChanges)
        XCTAssertEqual(try fixture.regularFileBytes(), sourceBefore)
        let commands = await repository.commands()
        XCTAssertEqual(commands.count, 2)
        XCTAssertEqual(commands[0].operationID, commands[1].operationID)
        XCTAssertEqual(commands[0].entryID, commands[1].entryID)
        XCTAssertEqual(commands[0].title, "Recovered")
        XCTAssertEqual(commands[0].body, "Body\n")
        XCTAssertEqual(commands[0].creationMetadata?.isStarred, true)
        XCTAssertEqual(commands[0].creationMetadata?.pinnedMedia, [pinned])
        XCTAssertEqual(commands[0].creationMetadata?.hiddenMedia, [hidden])
        XCTAssertEqual(
            Set(commands[0].mediaRefs.map(\.stableKey)),
            Set([pinned.stableKey, hidden.stableKey])
        )
    }

    func testImporterRejectsStaleSelectionWithoutMutation() async throws {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        var sidecar = makeSidecar(date: "2026-07-21", title: "Before")
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-21 2",
            markdown: Data("# Before\n\nBody".utf8),
            sidecar: try encode(sidecar)
        )
        let snapshot = try JournalConflictInboxScanner(rootURL: fixture.root).scan()
        let artifact = try XCTUnwrap(snapshot.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: snapshot.generation
        )
        sidecar.title = "After"
        try fixture.write(
            try encode(sidecar),
            collection: "entries",
            stem: "2026-07-21 2",
            extension: "json"
        )
        let repository = ConflictImportFakeRepository()
        let importer = try JournalConflictCopyImporter(
            rootURL: fixture.root,
            mutationService: JournalRepositoryMutationService(repository: repository)
        )

        let resolution = await importer.importCopy(selection)
        XCTAssertEqual(resolution, .staleSelection)
        let commands = await repository.commands()
        XCTAssertTrue(commands.isEmpty)
    }

    func testImportedConflictArchivesTransactionallyAndRetryIsIdempotent()
        async throws
    {
        let fixture = try ConflictInboxFixture()
        defer { fixture.remove() }
        let pinned = MediaRef(globalKey: "cloud:archive-pinned", filename: "pinned.jpg")
        let hidden = MediaRef(globalKey: "cloud:archive-hidden", filename: "hidden.jpg")
        var sourceSidecar = makeSidecar(
            date: "2026-07-22",
            title: "Recovered",
            starred: true
        )
        sourceSidecar.mediaRefs = [pinned, hidden]
        sourceSidecar.pinnedMedia = [pinned]
        sourceSidecar.hiddenMedia = [hidden]
        try fixture.writePair(
            collection: "entries",
            stem: "2026-07-22 2",
            markdown: Data("# Recovered\n\nBody\n".utf8),
            sidecar: try encode(sourceSidecar)
        )
        let scanner = try JournalConflictInboxScanner(rootURL: fixture.root)
        let snapshot = try scanner.scan()
        let artifact = try XCTUnwrap(snapshot.artifacts.first)
        let occurrence = try XCTUnwrap(artifact.occurrences.first)
        let selection = JournalConflictRemediationSelection(
            artifactID: artifact.id,
            occurrenceToken: occurrence.token,
            scanGeneration: snapshot.generation
        )
        let importedID = JournalConflictCopyImporter.deterministicEntryID(for: selection)
        let body = "Body\n"
        let digest = JournalMarkdownCodec.bodyDigest(for: body)
        let revision = PersistedRevision(
            sequence: 1,
            writerID: "archive-test",
            operationID: importedID.rawValue,
            observedDigest: digest
        )
        let importedStem = try StorageLocator.current(
            entryID: importedID,
            dateString: "2026-07-22"
        ).storageBasename
        let importedSidecar = JournalSidecar(
            schemaVersion: JournalSidecar.latestSupportedSchemaVersion,
            entryID: importedStem,
            date: "2026-07-22",
            title: "Recovered",
            isStarred: true,
            pinnedMedia: [pinned],
            hiddenMedia: [hidden],
            mediaRefs: [pinned, hidden],
            logicalEntryID: importedID,
            revision: revision,
            markdownBodyDigest: digest
        )
        try fixture.writePair(
            collection: "entries",
            stem: importedStem,
            markdown: try JournalMarkdownCodec.encode(
                body: body,
                entryID: importedID,
                revision: revision
            ),
            sidecar: try encode(importedSidecar)
        )

        let repositories = URL(
            fileURLWithPath: "/tmp/LocalJournalConflictArchiveSupport-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: repositories) }
        let rootID = try JournalRootID.descriptorAnchored(at: fixture.root)
        let support = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositories
        )
        let composition = try JournalRepositoryComposition(
            journalRootURL: fixture.root,
            supportLocation: support,
            requiredRootID: rootID,
            canonicalAccessCoordinator: UncoordinatedJournalCanonicalAccess()
        )
        let archive = JournalConflictArchiveService(
            rootURL: fixture.root,
            scanner: scanner,
            fileSystem: composition.canonicalFileSystem,
            transaction: composition.transactionEngine,
            repositoryLock: composition.repositoryLock,
            coordinator: composition.canonicalAccessCoordinator
        )

        let firstArchive = try await archive.archiveImportedConflict(selection)
        XCTAssertEqual(firstArchive, .archived)
        let files = try fixture.regularFileBytes()
        XCTAssertFalse(files.keys.contains { $0.contains("2026-07-22 2.") })
        XCTAssertEqual(
            files.keys.filter { $0.hasPrefix("conflict-archive/v1/") }.count,
            2,
            "Unexpected archive contents: \(files.keys.sorted())"
        )
        XCTAssertEqual(try scanner.scan().artifacts.count, 0)
        let retryArchive = try await archive.archiveImportedConflict(selection)
        XCTAssertEqual(retryArchive, .alreadyArchived)
        let canonical = try JournalPersistence(
            rootURL: fixture.root,
            fileSystem: composition.canonicalFileSystem
        ).snapshot()
        XCTAssertNotNil(canonical.active.first { $0.id == importedID })
    }
}

private struct ConflictInboxFixture {
    let root: URL

    init() throws {
        root = URL(
            fileURLWithPath: "/private/tmp/LocalJournalConflictInbox-\(UUID().uuidString)",
            isDirectory: true
        ).resolvingSymlinksInPath().standardizedFileURL
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func month(collection: String, date: String) throws -> URL {
        let parts = date.split(separator: "-")
        let month = root.appendingPathComponent(
            "\(collection)/\(parts[0])/\(parts[1])",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        return month
    }

    func writePair(
        collection: String,
        stem: String,
        markdown: Data,
        sidecar: Data
    ) throws {
        try write(markdown, collection: collection, stem: stem, extension: "md")
        try write(sidecar, collection: collection, stem: stem, extension: "json")
    }

    func write(
        _ data: Data,
        collection: String,
        stem: String,
        extension pathExtension: String
    ) throws {
        let date = String(stem.prefix(10))
        let directory = try month(collection: collection, date: date)
        try data.write(to: directory.appendingPathComponent(stem).appendingPathExtension(pathExtension))
    }

    func regularFileBytes() throws -> [String: Data] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return [:] }
        var result: [String: Data] = [:]
        for case let url as URL in enumerator {
            guard (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                continue
            }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            result[relative] = try Data(contentsOf: url)
        }
        return result
    }
}

private func makeSidecar(
    date: String,
    title: String,
    starred: Bool = false,
    trashed: Bool = false
) -> JournalSidecar {
    JournalSidecar(
        entryID: date,
        date: date,
        title: title,
        isStarred: starred,
        isTrashed: trashed,
        lastEditedDevice: "test-device",
        updatedAt: Date(timeIntervalSince1970: 1_700_000_000)
    )
}

private func encode(_ sidecar: JournalSidecar) throws -> Data {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(sidecar)
}

private actor ConflictImportFakeRepository: JournalRepository {
    private var recordedCommands: [CreateEntryCommand] = []
    private var entries: [EntryID: VersionedEntry] = [:]

    func commands() -> [CreateEntryCommand] { recordedCommands }

    func snapshot() async throws -> JournalSnapshot {
        JournalSnapshot(active: Array(entries.values), trash: [])
    }

    func entry(id: EntryID) async throws -> VersionedEntry {
        guard let value = entries[id] else {
            throw JournalRepositoryError.entryNotFound(id)
        }
        return value
    }

    func create(_ command: CreateEntryCommand) async -> RepositoryResult<VersionedEntry> {
        recordedCommands.append(command)
        if let existing = entries[command.entryID] {
            guard recordedCommands.dropLast().contains(command) else {
                return .rejected(
                    operationID: command.operationID,
                    error: RepositoryRejection(code: .operationIDPayloadMismatch)
                )
            }
            return .alreadyApplied(operationID: command.operationID, value: existing)
        }
        guard let date = DateFormatting.day(from: command.locator.dateString) else {
            return .rejected(
                operationID: command.operationID,
                error: RepositoryRejection(code: .invalidCommand)
            )
        }
        let metadata = command.creationMetadata
        let sidecar = JournalSidecar(
            schemaVersion: JournalSidecar.latestSupportedSchemaVersion,
            entryID: command.locator.storageBasename,
            date: command.locator.dateString,
            title: command.title,
            isStarred: metadata?.isStarred ?? false,
            pinnedMedia: metadata?.pinnedMedia ?? command.mediaRefs,
            hiddenMedia: metadata?.hiddenMedia ?? [],
            mediaRefs: command.mediaRefs,
            logicalEntryID: command.entryID,
            revision: PersistedRevision(
                sequence: 1,
                writerID: "conflict-import-test",
                operationID: command.operationID,
                observedDigest: String(repeating: "a", count: 64)
            ),
            markdownBodyDigest: String(repeating: "a", count: 64)
        )
        let revision = try! Revision(
            entryID: command.entryID,
            locator: command.locator,
            persistedRevision: sidecar.revision,
            observedDigest: String(repeating: "b", count: 64)
        )
        let created = VersionedEntry(
            id: command.entryID,
            entry: JournalEntry(
                date: date,
                body: command.body,
                sidecar: sidecar,
                entryID: command.locator.storageBasename
            ),
            revision: revision,
            locator: command.locator
        )
        entries[created.id] = created
        return .applied(operationID: command.operationID, value: created)
    }

    func save(_ command: SaveEntryCommand) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .invalidCommand))
    }

    func setStarred(
        _ command: SetStarredCommand
    ) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .invalidCommand))
    }

    func applyMedia(
        _ command: MediaMutationCommand
    ) async -> RepositoryResult<VersionedEntry> {
        .rejected(operationID: command.operationID, error: .init(code: .invalidCommand))
    }

    func lifecycle(
        _ command: LifecycleCommand
    ) async -> RepositoryResult<LifecycleValue> {
        .rejected(operationID: command.operationID, error: .init(code: .invalidCommand))
    }

    func batch(
        _ command: BatchLifecycleCommand
    ) async -> RepositoryResult<[LifecycleValue]> {
        .rejected(operationID: command.operationID, error: .init(code: .invalidCommand))
    }

    func reconcileOperation(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        .unknown(operationID: operation.operationID)
    }

    func operationStatus(
        _ operation: JournalRepositoryOperation
    ) async -> RepositoryOperationStatus<[EntryID]> {
        .unknown(operationID: operation.operationID)
    }

    func branchSnapshot() async throws -> JournalEntryBranchSnapshot {
        try JournalEntryBranchGraph.validate(events: [])
    }
}

private final class ReadOnlyFaultFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let faults: [String: Int32]
    private let lock = NSLock()
    private var mutations = 0

    init(base: POSIXJournalFileSystem, faults: [String: Int32]) {
        self.base = base
        self.faults = faults
    }

    var mutationCallCount: Int { lock.withLock { mutations } }

    func itemType(at url: URL) throws -> JournalFileSystemItemType { try base.itemType(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] { try base.contentsOfDirectory(at: url) }
    func readRegularFile(at url: URL) throws -> Data {
        if let code = faults[url.lastPathComponent] {
            throw JournalFileSystemError.posix(operation: "read", path: "<redacted>", code: code)
        }
        return try base.readRegularFile(at: url)
    }

    func createDirectory(at url: URL) throws { try mutation() }
    func writeNewRegularFile(_ data: Data, to url: URL) throws { try mutation() }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws { try mutation() }
    func removeRegularFile(at url: URL) throws { try mutation() }
    func removeEmptyDirectory(at url: URL) throws { try mutation() }
    func synchronizeRegularFile(at url: URL) throws { try mutation() }
    func synchronizeDirectory(at url: URL) throws { try mutation() }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }

    private func mutation() throws {
        lock.withLock { mutations += 1 }
        throw JournalFileSystemError.posix(operation: "mutation", path: "<redacted>", code: EPERM)
    }
}

private final class TraversalInjectingFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let lock = NSLock()
    private var mutations = 0
    private var outsideReads = 0

    init(base: POSIXJournalFileSystem) {
        self.base = base
    }

    var mutationCallCount: Int { lock.withLock { mutations } }
    var outsideReadCount: Int { lock.withLock { outsideReads } }

    func itemType(at url: URL) throws -> JournalFileSystemItemType { try base.itemType(at: url) }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        var values = try base.contentsOfDirectory(at: url)
        if url.lastPathComponent == "10" {
            values.append(
                URL(fileURLWithPath: url.path + "/../outside/2026-10-01 2.md")
            )
        }
        return values
    }
    func readRegularFile(at url: URL) throws -> Data {
        if url.path.contains("/outside/") { lock.withLock { outsideReads += 1 } }
        return try base.readRegularFile(at: url)
    }

    func createDirectory(at url: URL) throws { try mutation() }
    func writeNewRegularFile(_ data: Data, to url: URL) throws { try mutation() }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws { try mutation() }
    func removeRegularFile(at url: URL) throws { try mutation() }
    func removeEmptyDirectory(at url: URL) throws { try mutation() }
    func synchronizeRegularFile(at url: URL) throws { try mutation() }
    func synchronizeDirectory(at url: URL) throws { try mutation() }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }

    private func mutation() throws {
        lock.withLock { mutations += 1 }
        throw JournalFileSystemError.posix(operation: "mutation", path: "<redacted>", code: EPERM)
    }
}

private final class MutatingReadFileSystem: JournalFileSystem, @unchecked Sendable {
    private let base: POSIXJournalFileSystem
    private let mutation: @Sendable (URL) throws -> Void
    private let lock = NSLock()
    private var didMutate = false
    private var forbiddenMutationCalls = 0

    init(
        base: POSIXJournalFileSystem,
        mutation: @escaping @Sendable (URL) throws -> Void
    ) {
        self.base = base
        self.mutation = mutation
    }

    var mutationCallCount: Int { lock.withLock { forbiddenMutationCalls } }

    func itemType(at url: URL) throws -> JournalFileSystemItemType {
        try base.itemType(at: url)
    }
    func contentsOfDirectory(at url: URL) throws -> [URL] {
        try base.contentsOfDirectory(at: url)
    }
    func readRegularFile(at url: URL) throws -> Data {
        let data = try base.readRegularFile(at: url)
        let shouldMutate = lock.withLock { () -> Bool in
            guard !didMutate, url.pathExtension == "md" else { return false }
            didMutate = true
            return true
        }
        if shouldMutate { try mutation(url) }
        return data
    }

    func createDirectory(at url: URL) throws { try forbidden() }
    func writeNewRegularFile(_ data: Data, to url: URL) throws { try forbidden() }
    func moveReplacingRegularFile(at sourceURL: URL, to destinationURL: URL) throws {
        try forbidden()
    }
    func removeRegularFile(at url: URL) throws { try forbidden() }
    func removeEmptyDirectory(at url: URL) throws { try forbidden() }
    func synchronizeRegularFile(at url: URL) throws { try forbidden() }
    func synchronizeDirectory(at url: URL) throws { try forbidden() }
    func volumeSupportsCaseSensitiveNames(at url: URL) -> Bool? {
        base.volumeSupportsCaseSensitiveNames(at: url)
    }

    private func forbidden() throws {
        lock.withLock { forbiddenMutationCalls += 1 }
        throw JournalFileSystemError.posix(
            operation: "forbidden mutation", path: "<redacted>", code: EPERM
        )
    }
}
