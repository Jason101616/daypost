import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore

final class FoundationManagedPortableExportExactACKTests: XCTestCase {
    func testVerifiedExportAcknowledgesOnlyExactEntryHeadAndTarget() async throws {
        let fixture = try ManagedPortableExportExactACKFixture(
            label: "multi-target"
        )
        defer { fixture.remove() }
        let store = try await fixture.createStore()
        let committed = try await fixture.commitSnapshot(store: store)
        try fixture.insertAdditionalTarget(
            entryID: committed.entryID,
            headSetDigest: committed.headSetDigest,
            targetDigest: fixture.otherTargetDigest
        )
        let exporter = JournalManagedPortableExporter(
            store: store,
            destinationRootURL: fixture.exportURL
        )

        let outcome = try await exporter.exportPending(
            observedAtMilliseconds: 20
        )
        guard case .exported = outcome else {
            return XCTFail("Expected a verified portable export")
        }

        XCTAssertEqual(
            try fixture.outboxStates(
                entryID: committed.entryID,
                headSetDigest: committed.headSetDigest
            ),
            [
                fixture.exactTargetDigest: 1,
                fixture.otherTargetDigest: 0,
            ],
            "One target receipt must not acknowledge another target for the same entry/head"
        )
        await store.close()
    }

    func testMissingOrTamperedPublishedReceiptCannotAcknowledgeOutbox()
        async throws {
        for damage in ManagedPortableExportReceiptDamage.allCases {
            let fixture = try ManagedPortableExportExactACKFixture(
                label: "receipt-\(damage.rawValue)"
            )
            defer { fixture.remove() }
            let store = try await fixture.createStore()
            let committed = try await fixture.commitSnapshot(store: store)
            let damageProbe = ManagedExportReceiptDamageProbe()
            let exporter = JournalManagedPortableExporter(
                store: store,
                destinationRootURL: fixture.exportURL,
                fileManager: ManagedExportReceiptSabotagingFileManager(
                    destinationRootURL: fixture.exportURL,
                    damage: damage,
                    probe: damageProbe
                )
            )

            do {
                let outcome = try await exporter.exportPending(
                    observedAtMilliseconds: 20
                )
                XCTFail(
                    "Receipt damage must fail closed before ACK, got \(outcome)"
                )
            } catch {
                // The exact pending state below is the authority-bearing result.
            }

            XCTAssertTrue(
                damageProbe.didApplyDamage,
                "The fixture must damage the published receipt before completion"
            )
            XCTAssertEqual(
                try fixture.outboxStates(
                    entryID: committed.entryID,
                    headSetDigest: committed.headSetDigest
                ),
                [fixture.exactTargetDigest: 0],
                "Missing or tampered receipt evidence must leave the exact target pending"
            )
            await store.close()
        }
    }

    func testEqualAncestorAndDescendantLegacyRootOverlapNeverWritesOrACKs()
        async throws {
        for overlap in ManagedPortableExportLegacyOverlap.allCases {
            let fixture = try ManagedPortableExportExactACKFixture(
                label: "legacy-overlap-\(overlap.rawValue)"
            )
            defer { fixture.remove() }
            let store = try await fixture.createStore()
            let committed = try await fixture.commitSnapshot(store: store)
            try FileManager.default.createDirectory(
                at: fixture.legacyRootURL,
                withIntermediateDirectories: true
            )
            let sentinelURL = fixture.legacyRootURL.appendingPathComponent(
                "legacy-authority-sentinel"
            )
            let sentinel = Data("legacy authority must remain exact".utf8)
            try sentinel.write(to: sentinelURL, options: .atomic)
            let destination = fixture.destination(for: overlap)
            let exporter = JournalManagedPortableExporter(
                store: store,
                destinationRootURL: destination,
                legacyAuthorityRootURL: fixture.legacyRootURL
            )

            do {
                _ = try await exporter.exportPending(observedAtMilliseconds: 20)
                XCTFail("Expected \(overlap.rawValue) legacy-root overlap rejection")
            } catch let error as JournalManagedPortableExportError {
                XCTAssertEqual(error, .destinationOverlapsLegacyAuthorityRoot)
            }

            XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinel)
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: destination.appendingPathComponent(
                        "managed-export-manifest.json"
                    ).path
                )
            )
            XCTAssertEqual(
                try fixture.outboxStates(
                    entryID: committed.entryID,
                    headSetDigest: committed.headSetDigest
                ),
                [fixture.exactTargetDigest: 0]
            )
            await store.close()
        }
    }
}

private enum ManagedPortableExportReceiptDamage: String, CaseIterable {
    case missing
    case tampered
}

private enum ManagedPortableExportLegacyOverlap: String, CaseIterable {
    case equal
    case ancestor
    case descendant
}

private final class ManagedExportReceiptSabotagingFileManager: FileManager,
    @unchecked Sendable {
    private let destinationRootURL: URL
    private let damage: ManagedPortableExportReceiptDamage
    private let probe: ManagedExportReceiptDamageProbe

    init(
        destinationRootURL: URL,
        damage: ManagedPortableExportReceiptDamage,
        probe: ManagedExportReceiptDamageProbe
    ) {
        self.destinationRootURL = destinationRootURL
        self.damage = damage
        self.probe = probe
        super.init()
    }

    override func fileExists(atPath path: String) -> Bool {
        applyDamageAfterPublicationIfNeeded(whileChecking: path)
        return super.fileExists(atPath: path)
    }

    private func applyDamageAfterPublicationIfNeeded(whileChecking path: String) {
        probe.withPendingDamage {
            let manifestURL = destinationRootURL.appendingPathComponent(
                "managed-export-manifest.json"
            )
            guard path != manifestURL.path,
                  super.fileExists(atPath: manifestURL.path) else { return false }
            switch damage {
            case .missing:
                try? super.removeItem(at: manifestURL)
            case .tampered:
                try? Data("{\"tampered\":true}".utf8).write(
                    to: manifestURL,
                    options: .atomic
                )
            }
            return true
        }
    }
}

private final class ManagedExportReceiptDamageProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var damageApplied = false

    var didApplyDamage: Bool {
        lock.withLock { damageApplied }
    }

    func withPendingDamage(_ operation: () -> Bool) {
        lock.withLock {
            guard !damageApplied else { return }
            damageApplied = operation()
        }
    }
}

private struct ManagedPortableExportExactACKFixture {
    struct CommittedSnapshot {
        let entryID: String
        let headSetDigest: String
    }

    let rootURL: URL
    let databaseURL: URL
    let exportURL: URL
    let legacyRootURL: URL
    let scope: JournalManagedStoreScope
    let entryID = try! EntryID("76000000-0000-4000-8000-000000000001")
    let operationID = UUID(
        uuidString: "77000000-0000-4000-8000-000000000001"
    )!
    let exactTargetDigest: String
    let otherTargetDigest: String

    init(label: String) throws {
        rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "localjournal-export-exact-ack-\(label)-\(UUID().uuidString)",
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
            namespaceID: String(repeating: "8", count: 64),
            localStoreID: "export-exact-ack-\(UUID().uuidString)",
            migrationEpoch: "export-exact-ack",
            createdAtMilliseconds: 1
        )
        exactTargetDigest = Self.digest("exact-export-target")
        otherTargetDigest = Self.digest("other-export-target")
    }

    func createStore() async throws -> JournalManagedStore {
        try await JournalManagedStore.create(at: databaseURL, scope: scope)
    }

    func commitSnapshot(
        store: JournalManagedStore
    ) async throws -> CommittedSnapshot {
        let semanticDigest = Self.digest("semantic")
        let snapshot = try JournalManagedSnapshotV1(
            journalDay: "2026-07-22",
            title: "Exact target",
            body: "Only one destination may be acknowledged",
            isStarred: false,
            isTrashed: false,
            createdAtMilliseconds: 1,
            createdAtProvenance: .nativeManagedCreate,
            updatedAtMilliseconds: 10,
            portableMediaReferences: [],
            pinnedPortableMediaIDs: [],
            hiddenPortableMediaIDs: []
        )
        let writer: JournalManagedWriterEvidence = .managedWriter(
            JournalManagedWriterV1(
                managedLineageID: String(repeating: "9", count: 64),
                managedLineageGeneration: 1,
                installationIdentityDigest: String(repeating: "a", count: 64),
                appBuild: 76,
                managedProtocolVersion: 1
            )
        )
        let event = try JournalManagedEventV1.snapshot(
            journalNamespaceID: scope.namespaceID,
            entryID: entryID,
            operationID: operationID,
            semanticCommandDigest: semanticDigest,
            parentEventHashes: [],
            writerEvidence: writer,
            snapshot: snapshot
        )
        let headSetDigest = Self.headSetDigest([event.selfHash])
        let canonicalEvent = try event.canonicalJSONData()
        let mutation = JournalManagedStoreMutation(
            namespaceID: scope.namespaceID,
            operationID: operationID.uuidString.lowercased(),
            semanticDigest: semanticDigest,
            canonicalManifest: canonicalEvent,
            members: [
                JournalManagedStoreMutation.Member(
                    entryID: entryID.description,
                    eventHash: event.selfHash,
                    canonicalEvent: canonicalEvent,
                    parentHashes: [],
                    completeHeadSetDigest: headSetDigest,
                    title: snapshot.title,
                    body: snapshot.body,
                    createdAtMilliseconds: snapshot.createdAtMilliseconds,
                    createdAtProvenance: snapshot.createdAtProvenance,
                    updatedAtMilliseconds: snapshot.updatedAtMilliseconds,
                    isStarred: false,
                    lifecycleState: 0,
                    conflictState: 0,
                    projectionGeneration: 1,
                    exportTargetDigest: exactTargetDigest
                ),
            ],
            syncChangeID: "export-exact-ack-operation",
            syncLogicalKind: 0,
            syncLogicalDigest: Self.digest("sync"),
            createdAtMilliseconds: 10
        )
        let outcome = try await store.applyCanonicalManaged(mutation)
        XCTAssertEqual(outcome, .committed)
        return CommittedSnapshot(
            entryID: entryID.description,
            headSetDigest: headSetDigest
        )
    }

    func insertAdditionalTarget(
        entryID: String,
        headSetDigest: String,
        targetDigest: String
    ) throws {
        let database = try openDatabase()
        defer { sqlite3_close(database) }
        let sql = """
        INSERT INTO export_outbox (
            namespace_id, entry_id, complete_head_set_digest,
            export_target_digest, state, attempt_count,
            next_attempt_at_ms, created_at_ms
        ) VALUES (
            '\(scope.namespaceID)', '\(entryID)', '\(headSetDigest)',
            '\(targetDigest)', 0, 0, NULL, 11
        )
        """
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ManagedPortableExportExactACKFixtureError.sqlite
        }
    }

    func outboxStates(
        entryID: String,
        headSetDigest: String
    ) throws -> [String: Int] {
        let database = try openDatabase(readOnly: true)
        defer { sqlite3_close(database) }
        let sql = """
        SELECT export_target_digest, state
        FROM export_outbox
        WHERE namespace_id = '\(scope.namespaceID)'
          AND entry_id = '\(entryID)'
          AND complete_head_set_digest = '\(headSetDigest)'
        ORDER BY export_target_digest
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedPortableExportExactACKFixtureError.sqlite
        }
        defer { sqlite3_finalize(statement) }
        var result: [String: Int] = [:]
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW,
                  let target = sqlite3_column_text(statement, 0) else {
                throw ManagedPortableExportExactACKFixtureError.sqlite
            }
            result[String(cString: target)] = Int(
                sqlite3_column_int64(statement, 1)
            )
        }
        return result
    }

    func destination(for overlap: ManagedPortableExportLegacyOverlap) -> URL {
        switch overlap {
        case .equal:
            legacyRootURL
        case .ancestor:
            rootURL
        case .descendant:
            legacyRootURL.appendingPathComponent(
                "Managed Journal Export",
                isDirectory: true
            )
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: rootURL)
    }

    private func openDatabase(readOnly: Bool = false) throws -> OpaquePointer {
        var database: OpaquePointer?
        let flags = readOnly
            ? SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
            : SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &database, flags, nil) == SQLITE_OK,
              let database else {
            throw ManagedPortableExportExactACKFixtureError.sqlite
        }
        return database
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func headSetDigest(_ hashes: [String]) -> String {
        var payload = Data()
        for hash in hashes.sorted() {
            var count = UInt64(hash.utf8.count).bigEndian
            withUnsafeBytes(of: &count) {
                payload.append(contentsOf: $0)
            }
            payload.append(Data(hash.utf8))
        }
        var scoped = Data("LocalJournal.ManagedHeadSet.v1".utf8)
        scoped.append(0)
        scoped.append(payload)
        return SHA256.hash(data: scoped)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private enum ManagedPortableExportExactACKFixtureError: Error {
    case sqlite
}
