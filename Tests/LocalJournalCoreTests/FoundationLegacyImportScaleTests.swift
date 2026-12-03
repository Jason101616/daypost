import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationLegacyImportScaleTests: XCTestCase {
    private let focusedTenThousandEntryLimit: TimeInterval = 600

    func testEmptyHundredAndFifteenHundredValidatedImportsPersistExactFixedPoints() async throws {
        for count in [0, 100, 1_500] {
            let fixture = try LegacyImportScaleFixture(label: "matrix-\(count)")
            defer { fixture.remove() }
            let startedAt = Date()

            let result = try await fixture.importToFixedPoint(
                entryCount: count,
                maximumArtifactCount: max(1, min(512, count))
            )
            let elapsed = Date().timeIntervalSince(startedAt)
            let elapsedText = String(format: "%.3f", elapsed)
            print(
                "PHASE3_SCALE entries=\(count) "
                    + "elapsed_seconds=\(elapsedText) "
                    + "restarts=\(result.restartCount)"
            )

            XCTAssertEqual(result.entryCount, count)
            XCTAssertEqual(result.finalLedger.importedArtifactCount, count)
            XCTAssertTrue(result.finalLedger.isComplete)
            XCTAssertGreaterThanOrEqual(result.restartCount, count == 0 ? 0 : 1)
            try fixture.assertPersistedScale(count: count, corpus: result.corpus)
        }
    }

    func testTenThousandValidatedSameDayEntriesRestartBoundedCursorAndRemainFixedPoint() async throws {
        let fixture = try LegacyImportScaleFixture(label: "ten-thousand")
        defer { fixture.remove() }
        let startedAt = Date()

        let result = try await fixture.importToFixedPoint(
            entryCount: 10_000,
            maximumArtifactCount: 2_000
        )
        let elapsed = Date().timeIntervalSince(startedAt)
        let elapsedText = String(format: "%.3f", elapsed)
        print(
            "PHASE3_SCALE entries=10000 elapsed_seconds=\(elapsedText) "
                + "restarts=\(result.restartCount)"
        )

        XCTAssertLessThanOrEqual(
            elapsed,
            focusedTenThousandEntryLimit,
            "10,000-entry focused import exceeded the fixed 600-second gate"
        )
        XCTAssertEqual(result.finalLedger.importedArtifactCount, 10_000)
        XCTAssertTrue(result.finalLedger.isComplete)
        XCTAssertEqual(result.restartCount, 5)
        try fixture.assertPersistedScale(count: 10_000, corpus: result.corpus)
    }

    #if os(macOS)
    func testTaskOwnedSyntheticCloneKeepsSourceAndSealedCloneFingerprintsStable() throws {
        let environment = ProcessInfo.processInfo.environment
        let evidenceBase: URL
        if let explicitRoot = environment["LOCALJOURNAL_PHASE3_EVIDENCE_ROOT"] {
            evidenceBase = URL(fileURLWithPath: explicitRoot, isDirectory: true)
        } else {
            evidenceBase = FileManager.default.temporaryDirectory.appendingPathComponent(
                "LocalJournalPhase3CloneEvidence",
                isDirectory: true
            )
        }
        // The clone helper intentionally rejects symlinked source paths. macOS
        // commonly exposes the task-owned temporary root through /var while
        // its physical path is /private/var, so canonicalize before creating
        // the fixture rather than weakening the helper's production guard.
        let standardizedEvidencePath = evidenceBase.standardizedFileURL.path
        let physicalEvidencePath: String
        if standardizedEvidencePath == "/var"
            || standardizedEvidencePath.hasPrefix("/var/")
            || standardizedEvidencePath == "/tmp"
            || standardizedEvidencePath.hasPrefix("/tmp/") {
            physicalEvidencePath = "/private" + standardizedEvidencePath
        } else {
            physicalEvidencePath = standardizedEvidencePath
        }
        let evidenceParent = URL(
            fileURLWithPath: physicalEvidencePath,
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: evidenceParent,
            withIntermediateDirectories: true
        )
        let runRoot = evidenceParent.appendingPathComponent(
            "synthetic-clone-\(UUID().uuidString)",
            isDirectory: true
        )
        let source = runRoot.appendingPathComponent("source", isDirectory: true)
        let nested = source.appendingPathComponent("entries/2026/07", isDirectory: true)
        let clone = runRoot.appendingPathComponent("sealed-clone", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("# task-owned synthetic fixture\n".utf8).write(
            to: nested.appendingPathComponent("entry.md")
        )
        try Data(#"{"schemaVersion":3,"date":"2026-07-22"}"#.utf8).write(
            to: nested.appendingPathComponent("entry.json")
        )

        let helper = repositoryRoot.appendingPathComponent(
            "scripts/lib/read-only-clone.sh"
        )
        let sourceBefore = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [source]
        )
        _ = try shellFunction(
            "localjournal_clone_from_read_only_source",
            helper: helper,
            arguments: [source, clone],
            finalArgument: sourceBefore
        )
        let sourceAfterCopy = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [source]
        )
        let cloneInitial = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [clone]
        )
        XCTAssertEqual(sourceAfterCopy, sourceBefore)
        XCTAssertEqual(cloneInitial, sourceBefore)

        try runExecutable("/bin/chmod", arguments: ["-R", "a-w", clone.path])
        let cloneSealedBefore = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [clone]
        )
        let sourceAfterSeal = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [source]
        )
        let cloneSealedAfter = try shellFunction(
            "localjournal_tree_fingerprint",
            helper: helper,
            arguments: [clone]
        )
        XCTAssertEqual(sourceAfterSeal, sourceBefore)
        XCTAssertEqual(cloneSealedAfter, cloneSealedBefore)

        let evidence = [
            "kind=task-owned-synthetic",
            "source_before=\(sourceBefore)",
            "source_after_copy=\(sourceAfterCopy)",
            "clone_initial=\(cloneInitial)",
            "source_after_seal=\(sourceAfterSeal)",
            "clone_sealed_before=\(cloneSealedBefore)",
            "clone_sealed_after=\(cloneSealedAfter)",
            "source_unchanged=true",
            "sealed_clone_unchanged=true",
            "personal_data_touched=false",
            "",
        ].joined(separator: "\n")
        try Data(evidence.utf8).write(
            to: runRoot.appendingPathComponent("fingerprint-evidence.txt")
        )
        print("PHASE3_CLONE_EVIDENCE \(runRoot.path)")
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func shellFunction(
        _ name: String,
        helper: URL,
        arguments: [URL],
        finalArgument: String? = nil
    ) throws -> String {
        var commandArguments = arguments.map(\.path)
        if let finalArgument { commandArguments.append(finalArgument) }
        return try runExecutable(
            "/bin/bash",
            arguments: [
                "-c",
                "set -euo pipefail; source \"$1\"; shift; \"$0\" \"$@\"",
                name,
                helper.path,
            ] + commandArguments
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
                domain: "FoundationLegacyImportScaleTests.Process",
                code: Int(process.terminationStatus),
                userInfo: [
                    NSLocalizedDescriptionKey:
                        String(data: stderr, encoding: .utf8) ?? "process failed",
                ]
            )
        }
        return (String(data: stdout, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    #endif
}

private struct LegacyImportScaleFixture {
    let rootURL: URL
    let databaseURL: URL
    let namespaceID = String(repeating: "a", count: 64)
    let migrationEpochDigest = String(repeating: "b", count: 64)
    let migrationSeedDigest = String(repeating: "c", count: 64)

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-legacy-import-scale-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    func importToFixedPoint(
        entryCount: Int,
        maximumArtifactCount: Int
    ) async throws -> LegacyImportScaleResult {
        let corpus = try makeCorpus(count: entryCount)
        let inventory = try JournalLegacyValidatedInventory.freeze(
            branchEvents: [],
            exactPairCandidates: corpus.map(\.candidate),
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
        XCTAssertEqual(inventory.importerArtifacts.count, entryCount)
        XCTAssertEqual(inventory.bindings.count, entryCount)
        XCTAssertTrue(
            inventory.bindings.allSatisfy { $0.rootKind == .historyAbsentVisible }
        )

        let handoff = try JournalLegacyShadowImportHandoff.freeze(
            artifacts: inventory.importerArtifacts,
            journalNamespaceID: namespaceID,
            migrationEpochDigest: migrationEpochDigest,
            migrationSeedDigest: migrationSeedDigest,
            sourceProtocolVersion: 4
        )
        let importer = JournalLegacyShadowImporter(localDeviceIdentity: "scale-fixture")
        var ledger: JournalLegacyShadowImportLedger?
        var restartCount = 0
        var storeCreated = false

        repeat {
            let planned = try importer.importBatch(
                handoff: handoff,
                artifacts: inventory.importerArtifacts,
                ledger: ledger,
                maximumArtifactCount: maximumArtifactCount
            )
            let store: JournalManagedStore
            if storeCreated {
                store = try await JournalManagedStore.open(at: databaseURL)
            } else {
                store = try await createStore()
                storeCreated = true
            }
            let outcome = try await store.applyLegacyImportBatch(
                JournalManagedLegacyImportBatch(
                    journalNamespaceID: namespaceID,
                    migrationEpochDigest: migrationEpochDigest,
                    validatedInventorySourceFingerprint:
                        inventory.sourceFingerprint,
                    importHandoff: handoff,
                    result: planned,
                    observedAtMilliseconds: 1_750_000_000_000 + Int64(planned.ledger.nextCursor)
                )
            )
            XCTAssertEqual(outcome, .committed(searchIndexed: true))
            ledger = planned.ledger
            _ = try await store.verifyIntegrity()
            await store.close()
            if !planned.ledger.isComplete { restartCount += 1 }
        } while ledger?.isComplete != true

        let finalLedger = try XCTUnwrap(ledger)
        let reopened = try await JournalManagedStore.open(at: databaseURL)
        let durable = try await reopened.legacyImportLedger(
            migrationEpochDigest: migrationEpochDigest
        )
        XCTAssertEqual(durable, finalLedger)
        let repeated = try importer.importBatch(
            handoff: handoff,
            artifacts: inventory.importerArtifacts,
            ledger: finalLedger,
            maximumArtifactCount: maximumArtifactCount
        )
        XCTAssertTrue(repeated.importedEvents.isEmpty)
        let repeatedOutcome = try await reopened.applyLegacyImportBatch(
            JournalManagedLegacyImportBatch(
                journalNamespaceID: namespaceID,
                migrationEpochDigest: migrationEpochDigest,
                validatedInventorySourceFingerprint:
                    inventory.sourceFingerprint,
                importHandoff: handoff,
                result: repeated,
                observedAtMilliseconds: 1_750_100_000_000
            )
        )
        XCTAssertEqual(repeatedOutcome, .alreadyCommitted(searchIndexed: true))
        let counts = try await reopened.counts()
        XCTAssertEqual(
            counts,
            JournalManagedStoreCounts(
                events: entryCount,
                operations: entryCount,
                operationMembers: entryCount,
                headCandidates: entryCount,
                projections: entryCount,
                syncOutboxItems: 0,
                exportOutboxItems: 0
            )
        )
        await reopened.close()
        return LegacyImportScaleResult(
            entryCount: entryCount,
            finalLedger: finalLedger,
            restartCount: restartCount + (entryCount == 0 ? 0 : 1),
            corpus: corpus
        )
    }

    func assertPersistedScale(
        count: Int,
        corpus: [LegacyImportScalePair]
    ) throws {
        let database = try LegacyImportScaleRawDatabase(url: databaseURL)
        defer { database.close() }
        for (table, expected) in [
            ("event_nodes", count),
            ("operations", count),
            ("operation_members", count),
            ("entry_head_candidates", count),
            ("entry_projection", count),
            ("legacy_import_artifacts", count),
            ("managed_entry_fts", count),
            ("sync_outbox", 0),
            ("export_outbox", 0),
        ] {
            XCTAssertEqual(
                try database.integer("SELECT COUNT(*) FROM \(table)"),
                expected,
                table
            )
        }
        XCTAssertEqual(try database.integer("SELECT COUNT(*) FROM migration_ledger"), 1)
        XCTAssertEqual(
            try database.integer(
                "SELECT COUNT(*) FROM search_index_state "
                    + "WHERE state = 1 "
                    + "AND source_projection_generation = \(count) "
                    + "AND indexed_projection_generation = \(count)"
            ),
            1
        )
        let projectionHasJournalDay = try database.columns(in: "entry_projection")
            .contains("journal_day")
        XCTAssertTrue(
            projectionHasJournalDay,
            "entry_projection must persist journal_day for same-day parity"
        )
        if count > 0, projectionHasJournalDay {
            XCTAssertEqual(
                try database.integer("SELECT COUNT(DISTINCT journal_day) FROM entry_projection"),
                1
            )
            XCTAssertEqual(
                try database.text("SELECT MIN(journal_day) FROM entry_projection"),
                "2026-07-22"
            )
        }
        for pair in corpus.prefix(6) {
            let projected = try database.textPair(
                table: "entry_projection",
                entryID: pair.entryID.description
            )
            let indexed = try database.textPair(
                table: "managed_entry_fts",
                entryID: pair.entryID.description
            )
            XCTAssertEqual(projected.title, pair.title)
            XCTAssertEqual(projected.body, pair.body)
            XCTAssertEqual(indexed.title, pair.title)
            XCTAssertEqual(indexed.body, pair.body)
        }
    }

    private func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(
            at: databaseURL,
            scope: JournalManagedStoreScope(
                namespaceID: namespaceID,
                localStoreID: "scale-\(UUID().uuidString)",
                migrationEpoch: migrationEpochDigest,
                createdAtMilliseconds: 1_750_000_000_000
            )
        )
    }

    private func makeCorpus(count: Int) throws -> [LegacyImportScalePair] {
        let special: [(String, String)] = [
            ("中文标题", "今天写下中文内容，检验分词与原始字节。"),
            ("English title", "Multiple lines\nremain byte-for-byte stable."),
            ("Emoji 🧪📓", "Family 👨‍👩‍👧‍👦 and flags 🇺🇸 stay intact."),
            ("Combining e\u{301}", "precomposed é and combining e\u{301} remain distinct"),
            ("IME 候选词", "拼音输入法：lüè，nǐ hǎo；候选词完成。"),
            ("かなカナ한글", "多语言 mixed-script body\nsecond line"),
        ]
        var result: [LegacyImportScalePair] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let text = index < special.count
                ? special[index]
                : ("Scale title \(index)", "Scale body \(index)")
            result.append(try makePair(index: index, title: text.0, body: text.1))
        }
        return result
    }

    private func makePair(
        index: Int,
        title: String,
        body: String
    ) throws -> LegacyImportScalePair {
        let entryID = EntryID(
            rawValue: UUID(
                uuidString: String(format: "74000000-0000-4000-8000-%012d", index)
            )!
        )
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-22"
        )
        let sidecar = JournalSidecar(
            schemaVersion: 2,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: title,
            updatedAt: Date(timeIntervalSince1970: 1_750_000_000 + Double(index))
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sidecarBytes = try encoder.encode(sidecar)
        let markdownBytes = try JournalMarkdownCodec.encodeLegacyBody(Data(body.utf8))
        return LegacyImportScalePair(
            entryID: entryID,
            title: title,
            body: body,
            candidate: JournalLegacyRawExactPairCandidate(
                locator: locator,
                markdownBytes: markdownBytes,
                sidecarBytes: sidecarBytes
            )
        )
    }
}

private struct LegacyImportScaleResult {
    let entryCount: Int
    let finalLedger: JournalLegacyShadowImportLedger
    let restartCount: Int
    let corpus: [LegacyImportScalePair]
}

private struct LegacyImportScalePair {
    let entryID: EntryID
    let title: String
    let body: String
    let candidate: JournalLegacyRawExactPairCandidate
}

private final class LegacyImportScaleRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              database != nil else {
            throw NSError(domain: "LegacyImportScaleRawDatabase", code: 1)
        }
    }

    func integer(_ sql: String) throws -> Int {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw error(code: 2)
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func text(_ sql: String) throws -> String {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw error(code: 3)
        }
        return String(cString: value)
    }

    func columns(in table: String) throws -> Set<String> {
        let statement = try prepare("PRAGMA table_info(\(table))")
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let value = sqlite3_column_text(statement, 1) else { continue }
            result.insert(String(cString: value))
        }
        return result
    }

    func textPair(table: String, entryID: String) throws -> (title: String, body: String) {
        let statement = try prepare(
            "SELECT title, body FROM \(table) WHERE entry_id = ?"
        )
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(statement, 1, entryID, -1, SQLITE_TRANSIENT_SCALE) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let title = sqlite3_column_text(statement, 0),
              let body = sqlite3_column_text(statement, 1) else {
            throw error(code: 4)
        }
        return (String(cString: title), String(cString: body))
    }

    func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let database else { throw error(code: 5) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw error(code: 6)
        }
        return statement
    }

    private func error(code: Int) -> NSError {
        NSError(domain: "LegacyImportScaleRawDatabase", code: code)
    }
}

private let SQLITE_TRANSIENT_SCALE = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)
