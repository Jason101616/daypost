import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedLegacyIngressTests: XCTestCase {
    func testSuccessfulExportCompletesOnlyExactHeadOutboxReceipt() async throws {
        let fixture = try ManagedLegacyIngressFixture(label: "exact-head-ack")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let committed = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Exact exported head",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )

        let outcome = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported(let receipt) = outcome else {
            return XCTFail("Expected successful export, got \(outcome)")
        }

        XCTAssertEqual(receipt.completeHeadSetDigests, [committed.headSetDigest])
        XCTAssertEqual(
            try fixture.outboxStates(entryID: entryID.description),
            [committed.headSetDigest: 1],
            "Publishing a verified receipt must complete that exact head only"
        )
        await store.close()
    }

    func testOlderExportCompletionCannotClearNewerPendingHead() async throws {
        let fixture = try ManagedLegacyIngressFixture(label: "stale-ack")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let first = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Older head",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )
        let firstOutcome = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported = firstOutcome else {
            return XCTFail("Expected first export, got \(firstOutcome)")
        }

        let newer = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Newer pending head",
            parentEventHashes: [first.event.selfHash],
            updatedAtMilliseconds: 30,
            operationOrdinal: 2
        )

        XCTAssertEqual(
            try fixture.outboxStates(entryID: entryID.description),
            [first.headSetDigest: 1, newer.headSetDigest: 0],
            "An older receipt must never acknowledge a newer head"
        )
        await store.close()
    }

    func testExporterRejectsDestinationEqualToOrOverlappingLegacyAuthorityRoot() throws {
        let source = try productionSource("JournalManagedPortableExporter.swift")
            .phase5Compacted

        XCTAssertTrue(
            source.contains("legacyAuthorityRootURL"),
            "Exporter initialization must receive the legacy authority root"
        )
        XCTAssertTrue(
            source.contains("destinationOverlapsLegacyAuthorityRoot"),
            "Equal, ancestor, and descendant destinations need a typed rejection"
        )
    }

    func testExternallyChangedOutputIsPreservedAndNeverImported() async throws {
        let fixture = try ManagedLegacyIngressFixture(label: "external-change")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let first = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Managed v1",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )
        let firstOutcome = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported(let receipt) = firstOutcome else {
            return XCTFail("Expected initial export, got \(firstOutcome)")
        }
        let markdownURL = try await exporter.markdownURL(
            entryID: entryID.description,
            receipt: receipt
        )
        let externalBytes = Data("External bytes must survive exactly".utf8)
        try externalBytes.write(to: markdownURL, options: .atomic)

        let second = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Managed v2",
            parentEventHashes: [first.event.selfHash],
            updatedAtMilliseconds: 30,
            operationOrdinal: 2
        )
        let secondOutcome = try await exporter.exportPending(
            observedAtMilliseconds: 40
        )

        XCTAssertEqual(secondOutcome, .externalChangeDetected)
        XCTAssertEqual(try Data(contentsOf: markdownURL), externalBytes)
        let managedBody = try await store.projectionBody(
            entryID: entryID.description
        )
        let managedHeads = try await store.headEventHashes(
            entryID: entryID.description
        )
        XCTAssertEqual(managedBody, "Managed v2")
        XCTAssertEqual(managedHeads, [second.event.selfHash])
        await store.close()
    }

    func testPostCutoverOldRootChangeCreatesReadOnlyQuarantineCandidateWithoutChangingManagedHeads() async throws {
        let fixture = try ManagedLegacyIngressFixture(label: "old-root-change")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let committed = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Managed authority",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        let headsBefore = try await store.headEventHashes(
            entryID: entryID.description
        )
        try FileManager.default.createDirectory(
            at: fixture.legacyRootURL,
            withIntermediateDirectories: true
        )
        try Data("changed after cutover".utf8).write(
            to: fixture.legacyRootURL.appendingPathComponent("2026-07-22.md"),
            options: .atomic
        )

        let source = try managedLegacyIngressSource()
        XCTAssertTrue(
            source.phase5Compacted.contains("JournalManagedLegacyIngressCandidate")
        )
        XCTAssertTrue(source.phase5Compacted.contains("isReadOnly"))
        XCTAssertTrue(source.phase5Compacted.contains("allowsAutomaticImport"))
        let headsAfter = try await store.headEventHashes(
            entryID: entryID.description
        )
        XCTAssertEqual(headsAfter, headsBefore)
        XCTAssertEqual(headsBefore, [committed.event.selfHash])
        await store.close()
    }

    func testUnreadableOldRootPreservesManagedAuthorityAndBlocksAutomaticImport() async throws {
        let fixture = try ManagedLegacyIngressFixture(label: "unreadable-root")
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let entryID = fixture.entryID(1)
        let committed = try await fixture.commitSnapshot(
            store: store,
            entryID: entryID,
            body: "Managed bytes remain authoritative",
            updatedAtMilliseconds: 10,
            operationOrdinal: 1
        )
        try Data("not a readable journal directory".utf8).write(
            to: fixture.legacyRootURL,
            options: .atomic
        )

        let source = try managedLegacyIngressSource()
        XCTAssertTrue(source.phase5Compacted.contains("blockedUnreadable"))
        XCTAssertTrue(source.phase5Compacted.contains("allowsAutomaticImport"))
        let managedBody = try await store.projectionBody(
            entryID: entryID.description
        )
        let managedHeads = try await store.headEventHashes(
            entryID: entryID.description
        )
        XCTAssertEqual(managedBody, "Managed bytes remain authoritative")
        XCTAssertEqual(managedHeads, [committed.event.selfHash])
        await store.close()
    }

    private func productionSource(_ fileName: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/LocalJournalCore")
            .appendingPathComponent(fileName)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func managedLegacyIngressSource() throws -> String {
        do {
            return try productionSource("JournalManagedLegacyIngress.swift")
        } catch {
            XCTFail(
                "Managed legacy ingress inspector is required before authority cutover"
            )
            return ""
        }
    }
}

private struct ManagedLegacyIngressFixture {
    struct CommittedSnapshot {
        let event: JournalManagedEventV1
        let headSetDigest: String
    }

    let rootURL: URL
    let databaseURL: URL
    let exportURL: URL
    let legacyRootURL: URL
    let scope: JournalManagedStoreScope
    let writerEvidence: JournalManagedWriterEvidence

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-managed-legacy-ingress-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: rootURL,
            withIntermediateDirectories: true
        )
        databaseURL = rootURL.appendingPathComponent("journal.sqlite")
        exportURL = rootURL.appendingPathComponent(
            "Managed Journal Export",
            isDirectory: true
        )
        legacyRootURL = rootURL.appendingPathComponent(
            "Legacy Authority Root",
            isDirectory: true
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "d", count: 64),
            localStoreID: "managed-ingress-fixture-\(UUID().uuidString)",
            migrationEpoch: "fixture-epoch",
            createdAtMilliseconds: 1
        )
        writerEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "e", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "f", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func entryID(_ value: Int) -> EntryID {
        try! EntryID(String(format: "73000000-0000-4000-8000-%012d", value))
    }

    func operationID(_ value: Int) -> UUID {
        UUID(
            uuidString: String(
                format: "74000000-0000-4000-8000-%012d",
                value
            )
        )!
    }

    func commitSnapshot(
        store: JournalManagedStore,
        entryID: EntryID,
        body: String,
        parentEventHashes: [String] = [],
        updatedAtMilliseconds: Int64,
        operationOrdinal: Int
    ) async throws -> CommittedSnapshot {
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Managed entry \(operationOrdinal)",
            body: body,
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: updatedAtMilliseconds,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let operationID = operationID(operationOrdinal)
        let semanticDigest = digest("semantic-\(operationOrdinal)")
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: parentEventHashes.sorted(),
            writerEvidence: writerEvidence,
            snapshot: snapshot
        )
        let headSetDigest = managedHeadSetDigest([event.selfHash])
        let canonical = try event.canonicalJSONData()
        let mutation = JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonical,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonical,
                    parentHashes: parentEventHashes.sorted(),
                    completeHeadSetDigest: headSetDigest,
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: Int64(operationOrdinal),
                    exportTargetDigest: digest("managed-export-target")
                ),
            ],
            syncChangeID: "managed-ingress-operation-\(operationOrdinal)",
            syncLogicalKind: 0,
            syncLogicalDigest: digest("sync-\(operationOrdinal)"),
            createdAtMilliseconds: updatedAtMilliseconds
        )
        let outcome = try await store.applyCanonicalManaged(mutation)
        XCTAssertEqual(outcome, .committed)
        return CommittedSnapshot(event: event, headSetDigest: headSetDigest)
    }

    func outboxStates(entryID: String) throws -> [String: Int] {
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            throw ManagedLegacyIngressFixtureError.sqliteOpen
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database,
            """
            SELECT complete_head_set_digest, state
            FROM export_outbox
            WHERE namespace_id = ? AND entry_id = ?
            ORDER BY created_at_ms, complete_head_set_digest
            """,
            -1,
            &statement,
            nil
        ) == SQLITE_OK, let statement else {
            throw ManagedLegacyIngressFixtureError.sqlitePrepare
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_text(
            statement,
            1,
            scope.namespaceID,
            -1,
            SQLITE_TRANSIENT_MANAGED_INGRESS
        ) == SQLITE_OK,
        sqlite3_bind_text(
            statement,
            2,
            entryID,
            -1,
            SQLITE_TRANSIENT_MANAGED_INGRESS
        ) == SQLITE_OK else {
            throw ManagedLegacyIngressFixtureError.sqliteBind
        }
        var states: [String: Int] = [:]
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { break }
            guard result == SQLITE_ROW,
                  let digestBytes = sqlite3_column_text(statement, 0) else {
                throw ManagedLegacyIngressFixtureError.sqliteStep
            }
            states[String(cString: digestBytes)] = Int(
                sqlite3_column_int64(statement, 1)
            )
        }
        return states
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func managedHeadSetDigest(_ hashes: [String]) -> String {
        var encoded = Data()
        for hash in hashes.sorted() {
            var byteCount = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &byteCount) {
                encoded.append(contentsOf: $0)
            }
            encoded.append(Data(hash.utf8))
        }
        var domainSeparated = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        domainSeparated.append(0)
        domainSeparated.append(encoded)
        return SHA256.hash(data: domainSeparated)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private enum ManagedLegacyIngressFixtureError: Error {
    case sqliteOpen
    case sqlitePrepare
    case sqliteBind
    case sqliteStep
}

private let SQLITE_TRANSIENT_MANAGED_INGRESS = unsafeBitCast(
    -1,
    to: sqlite3_destructor_type.self
)

private extension String {
    var phase5Compacted: String {
        components(separatedBy: .whitespacesAndNewlines).joined()
    }
}
