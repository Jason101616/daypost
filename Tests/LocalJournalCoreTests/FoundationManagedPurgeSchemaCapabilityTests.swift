import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedPurgeSchemaCapabilityTests: XCTestCase {
    func testFreshCurrentSchemaAdmitsRedactedEventNodesAndIssuesCutoverCapability()
        async throws
    {
        let fixture = try ManagedPurgeSchemaCapabilityFixture(label: "fresh-current")
        defer { fixture.remove() }
        try await fixture.createStore()

        let database = try ManagedPurgeSchemaRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            database.userVersion(),
            JournalManagedStoreSchema.currentVersion
        )
        XCTAssertEqual(database.executeResult(fixture.redactedEventInsertSQL), SQLITE_OK)
        XCTAssertEqual(
            database.integer("SELECT COUNT(*) FROM event_nodes WHERE node_kind = 1"),
            1
        )
        try database.execute("DELETE FROM event_nodes")
        database.close()

        _ = try await JournalManagedAuthorityCutoverPreflight
            .issueFixtureCapability(
                for: fixture.preflightEvidence(),
                artifacts: fixture.artifacts(),
                repositoryLock: fixture.repositoryLock,
                fixtureRunToken: try fixture.reopenedRunToken()
            )
    }

    func testRestrictiveLegacyEventNodeCheckCannotIssueCutoverCapability() async throws {
        let fixture = try ManagedPurgeSchemaCapabilityFixture(
            label: "current-restrictive-legacy-check"
        )
        defer { fixture.remove() }
        try await fixture.createStore()

        var database = try ManagedPurgeSchemaRawDatabase(url: fixture.databaseURL)
        try database.rewriteEventNodesWithRestrictiveLegacyCheck()
        database.close()

        let migrated = try await JournalManagedStore.open(at: fixture.databaseURL)
        let migratedSchemaVersion = try await migrated.schemaVersion()
        XCTAssertEqual(
            migratedSchemaVersion,
            JournalManagedStoreSchema.currentVersion
        )
        await migrated.close()

        database = try ManagedPurgeSchemaRawDatabase(url: fixture.databaseURL)
        XCTAssertEqual(
            database.userVersion(),
            JournalManagedStoreSchema.currentVersion
        )
        XCTAssertEqual(
            database.executeResult(fixture.redactedEventInsertSQL),
            SQLITE_CONSTRAINT,
            "A current-version store retaining the restrictive legacy CHECK must reject redacted canonical events."
        )
        database.close()

        await XCTAssertThrowsErrorAsync(
            try await JournalManagedAuthorityCutoverPreflight
                .issueFixtureCapability(
                    for: fixture.preflightEvidence(),
                    artifacts: fixture.artifacts(),
                    repositoryLock: fixture.repositoryLock,
                    fixtureRunToken: try fixture.reopenedRunToken()
                )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityCutoverError,
                .preflightEvidenceMismatch
            )
        }
    }
}

private struct ManagedPurgeSchemaCapabilityFixture {
    let taskOwnedFactory: JournalTaskOwnedFixtureRunFactory
    let runID: UUID
    let ownerRootURL: URL
    let authorityBaseURL: URL
    let runRootURL: URL
    let legacyRootURL: URL
    let recoveryRootURL: URL
    let databaseURL: URL
    let manifestURL: URL
    let parityReportURL: URL
    let backupURL: URL
    let writerLockURL: URL
    let repositoryLock: JournalRepositoryLock
    let rootID: JournalRootID
    let scope: JournalManagedStoreScope
    let protectedMirror = ManagedPurgeAuthorityMirror()
    let keychainMirror = ManagedPurgeAuthorityMirror()
    let highWaterLedger: JournalManagedAuthorityHighWaterLedger

    init(label: String) throws {
        let factory = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        taskOwnedFactory = factory
        ownerRootURL = factory.taskOwnedIssuerContainerURL
        authorityBaseURL = factory.taskOwnedIssuerRootURL
        let token = try factory.allocateSyntheticRun()
        let layout = token.layout
        runID = layout.runID
        runRootURL = layout.runRootURL
        legacyRootURL = layout.legacyRootURL
        recoveryRootURL = layout.recoveryRootURL
        databaseURL = layout.databaseURL
        manifestURL = layout.manifestURL
        parityReportURL = layout.parityReportURL
        backupURL = layout.backupURL
        try Self.manifestBytes.write(to: manifestURL, options: .atomic)
        try Self.parityBytes.write(to: parityReportURL, options: .atomic)
        try Self.backupBytes.write(to: backupURL, options: .atomic)
        rootID = JournalRootID(
            identityMaterial: "task-owned-purge-schema-\(label)-\(runID.uuidString)"
        )
        scope = JournalManagedStoreScope(
            namespaceID: String(repeating: "6", count: 64),
            localStoreID: "purge-schema-store-\(runID.uuidString.lowercased())",
            migrationEpoch: String(repeating: "7", count: 64),
            createdAtMilliseconds: 1
        )
        highWaterLedger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        _ = try highWaterLedger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: String(repeating: "a", count: 64),
                accountScopeDigest: String(repeating: "b", count: 64),
                rootFingerprint: String(repeating: "c", count: 64),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
        repositoryLock = try JournalRepositoryLock(
            rootURL: legacyRootURL,
            recoveryRootURL: recoveryRootURL,
            authorityHighWaterLedger: highWaterLedger
        )
        writerLockURL = repositoryLock.lockFileURL
    }

    func createStore() async throws {
        let store = try await JournalManagedStore.create(
            at: databaseURL,
            scope: scope
        )
        await store.close()
    }

    func preflightEvidence() -> JournalManagedAuthorityCutoverPreflightEvidence {
        JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: .taskOwnedFixture,
            runID: runID,
            runRootURL: runRootURL,
            legacyRootURL: legacyRootURL,
            databaseURL: databaseURL,
            rootID: rootID,
            namespaceID: scope.namespaceID,
            localStoreID: scope.localStoreID,
            migrationEpochDigest: scope.migrationEpoch,
            manifestDigest: Self.sha256(Self.manifestBytes),
            lineageDigest: String(repeating: "9", count: 64),
            parityDigest: Self.sha256(Self.parityBytes),
            backupDigest: Self.sha256(Self.backupBytes),
            writerLockDigest: Self.sha256(Self.writerLockBytes),
            writerLockHeld: true,
            unresolvedWorkCount: 0,
            requiredFreeBytes: 1,
            availableFreeBytes: 2,
            cloudEventPublishEnabled: false,
            cloudEventFetchEnabled: false
        )
    }

    func artifacts() -> JournalManagedAuthorityCutoverArtifactSet {
        JournalManagedAuthorityCutoverArtifactSet(
            manifestURL: manifestURL,
            parityReportURL: parityReportURL,
            backupURL: backupURL,
            writerLockURL: writerLockURL
        )
    }

    func reopenedRunToken() throws -> JournalTaskOwnedFixtureRunToken {
        try taskOwnedFactory.reopen(runID: runID)
    }

    var redactedEventInsertSQL: String {
        """
        INSERT INTO event_nodes (
            namespace_id, event_hash, entry_id, operation_id,
            schema_version, node_kind, payload_kind,
            canonical_event, canonical_stub, purge_id,
            source_kind, inserted_at_ms
        ) VALUES (
            '\(scope.namespaceID)',
            '\(String(repeating: "d", count: 64))',
            '95000000-0000-4000-8000-000000000001',
            '95000000-0000-4000-8000-000000000002',
            1, 1, 1, NULL, X'00',
            '95000000-0000-4000-8000-000000000003', 0, 1
        )
        """
    }

    func remove() {
        taskOwnedFactory.removeTaskOwnedIssuer()
    }

    private static let manifestBytes = Data(
        "task-owned-purge-schema-manifest-v1".utf8
    )
    private static let parityBytes = Data(
        "task-owned-purge-schema-parity-v1".utf8
    )
    private static let backupBytes = Data(
        "task-owned-purge-schema-backup-v1".utf8
    )
    private static let writerLockBytes = Data()

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map {
            String(format: "%02x", $0)
        }.joined()
    }
}

private final class ManagedPurgeAuthorityMirror:
    JournalManagedAuthorityMirror,
    @unchecked Sendable
{
    private let lock = NSLock()
    private var storage: Data?

    func load() throws -> Data? {
        lock.withLock { storage }
    }

    func persist(_ data: Data) throws {
        lock.withLock { storage = data }
    }
}

private final class ManagedPurgeSchemaRawDatabase {
    private var database: OpaquePointer?

    init(url: URL) throws {
        guard sqlite3_open_v2(
            url.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX,
            nil
        ) == SQLITE_OK else {
            throw ManagedPurgeSchemaDatabaseError.open
        }
        try execute("PRAGMA foreign_keys = OFF")
    }

    deinit {
        close()
    }

    func userVersion() -> Int {
        integer("PRAGMA user_version")
    }

    func integer(_ sql: String) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { return -1 }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { return -1 }
        return Int(sqlite3_column_int64(statement, 0))
    }

    func executeResult(_ sql: String) -> Int32 {
        sqlite3_exec(database, sql, nil, nil, nil)
    }

    func execute(_ sql: String) throws {
        guard executeResult(sql) == SQLITE_OK else {
            throw ManagedPurgeSchemaDatabaseError.statement
        }
    }

    func rewriteEventNodesWithRestrictiveLegacyCheck() throws {
        let currentSQL = try text(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'event_nodes'"
        )
        let startMarker = "CHECK (\n        (node_kind = 0"
        guard let start = currentSQL.range(of: startMarker),
              let end = currentSQL.range(
                of: "\n    )",
                range: start.upperBound..<currentSQL.endIndex
              ) else {
            throw ManagedPurgeSchemaDatabaseError.schemaShape
        }
        var legacySQL = currentSQL
        legacySQL.replaceSubrange(
            start.lowerBound..<end.upperBound,
            with: "CHECK (node_kind = 0 AND canonical_event IS NOT NULL)"
        )
        legacySQL = legacySQL.replacingOccurrences(
            of: "CREATE TABLE event_nodes",
            with: "CREATE TABLE event_nodes_legacy"
        )

        try execute("PRAGMA legacy_alter_table = ON")
        try execute(legacySQL)
        try execute("DROP TABLE event_nodes")
        try execute("ALTER TABLE event_nodes_legacy RENAME TO event_nodes")
        // This fixture starts from a current empty task-owned store. Keep its
        // truthful schema version after replacing only the historical CHECK;
        // lowering user_version would falsely retain v10-only tables in a
        // synthetic v4 fixture and exercise unrelated v10 migration DDL.
        try execute(
            "PRAGMA user_version = \(JournalManagedStoreSchema.currentVersion)"
        )
    }

    private func text(_ sql: String) throws -> String {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else {
            throw ManagedPurgeSchemaDatabaseError.statement
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW,
              let value = sqlite3_column_text(statement, 0) else {
            throw ManagedPurgeSchemaDatabaseError.statement
        }
        return String(cString: value)
    }

    func close() {
        if let database {
            sqlite3_close_v2(database)
            self.database = nil
        }
    }
}

private enum ManagedPurgeSchemaDatabaseError: Error {
    case open
    case statement
    case schemaShape
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}
