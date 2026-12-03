import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityFixtureDualLeaseTests: XCTestCase {
    func testSuccessRetainsBothLeasesUntilExplicitAbortAndNeverBecomesEligible()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(label: "success")
        defer { fixture.remove() }
        let lease = try fixture.acquire()

        XCTAssertFalse(lease.isCutoverEligible)
        XCTAssertFalse((lease as Any) is any Encodable)
        XCTAssertFalse((lease as Any) is any Decodable)
        XCTAssertEqual(lease.sqliteEvidence.runID, fixture.token.layout.runID)
        XCTAssertEqual(lease.disposition, .holdingVerification)
        XCTAssertEqual(try fixture.independentSQLiteWrite(), SQLITE_BUSY)
        XCTAssertThrowsError(try fixture.useLegacyAuthority()) { error in
            guard case JournalRepositoryLockError.cutoverLeaseActive = error
            else {
                return XCTFail("Unexpected legacy-lock error: \(error)")
            }
        }

        try lease.abort()

        XCTAssertEqual(lease.disposition, .aborted)
        XCTAssertEqual(try fixture.independentSQLiteWrite(), SQLITE_OK)
        XCTAssertNoThrow(try fixture.useLegacyAuthority())
    }

    func testConsumedTokenAndCrossRunWriterDomainAreRejected() throws {
        let consumed = try ManagedAuthorityDualLeaseFixture(label: "consumed")
        let foreign = try ManagedAuthorityDualLeaseFixture(label: "foreign")
        defer {
            consumed.remove()
            foreign.remove()
        }
        _ = try consumed.token.consumeForPreflight()

        XCTAssertThrowsError(try consumed.acquire()) { error in
            XCTAssertEqual(
                error as? JournalTaskOwnedFixtureRunAuthorityError,
                .tokenConsumed
            )
        }
        XCTAssertNoThrow(try consumed.useLegacyAuthority())

        let local = try ManagedAuthorityDualLeaseFixture(label: "local")
        defer { local.remove() }
        XCTAssertThrowsError(
            try JournalManagedAuthorityFixtureDualLease.acquireTaskOwned(
                fixtureRunToken: foreign.token,
                repositoryLock: local.repositoryLock,
                authorityRootID: local.rootID,
                maximumSnapshotBytes: 8 * 1_024 * 1_024
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFixtureDualLeaseError,
                .fixtureBoundaryMismatch
            )
        }
        XCTAssertNoThrow(try local.useLegacyAuthority())
        let foreignLease = try foreign.acquire()
        try foreignLease.abort()
        XCTAssertEqual(try foreign.independentSQLiteWrite(), SQLITE_OK)
    }

    func testSQLiteAcquisitionFailureReleasesWriterLeaseAndLeavesLegacyUsable()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "sqlite-failure"
        )
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.token.layout.databaseURL)

        XCTAssertThrowsError(try fixture.acquire()) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthoritySQLiteSnapshotLeaseError,
                .unsafeDatabase
            )
        }
        XCTAssertNoThrow(try fixture.useLegacyAuthority())
    }

    func testPostSQLiteFailureAbortsSQLiteBeforeReleasingLegacyWriterLease()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "cleanup-order"
        )
        defer { fixture.remove() }
        let recorder = ManagedAuthorityDualLeaseLifecycleRecorder()

        XCTAssertThrowsError(
            try fixture.acquire(
                faultInjector: { checkpoint in
                    if checkpoint
                        == .afterSQLiteSnapshotLeaseAcquiredBeforeReturn {
                        throw ManagedAuthorityDualLeaseTestError.injected
                    }
                },
                lifecycleObserver: { event in
                    switch event {
                    case .sqliteLeaseAcquired:
                        recorder.append(
                            event,
                            sqliteResult: try? fixture
                                .independentSQLiteWrite(),
                            legacyResult: fixture.legacyAccessError()
                        )
                    case .sqliteLeaseAbortedBeforeWriterRelease:
                        recorder.append(
                            event,
                            sqliteResult: try? fixture
                                .independentSQLiteWrite(),
                            legacyResult: fixture.legacyAccessError()
                        )
                    case .writerLeaseReleased:
                        recorder.append(
                            event,
                            sqliteResult: try? fixture
                                .independentSQLiteWrite(),
                            legacyResult: fixture.legacyAccessError()
                        )
                    }
                }
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalManagedAuthorityFixtureDualLeaseError,
                .injectedFailure(
                    .afterSQLiteSnapshotLeaseAcquiredBeforeReturn
                )
            )
        }

        XCTAssertEqual(
            recorder.snapshots.map(\.event),
            [
                .sqliteLeaseAcquired,
                .sqliteLeaseAbortedBeforeWriterRelease,
                .writerLeaseReleased,
            ]
        )
        XCTAssertEqual(recorder.snapshots[0].sqliteResult, SQLITE_BUSY)
        XCTAssertEqual(
            recorder.snapshots[0].legacyResult,
            .cutoverLeaseActive
        )
        XCTAssertEqual(recorder.snapshots[1].sqliteResult, SQLITE_OK)
        XCTAssertEqual(
            recorder.snapshots[1].legacyResult,
            .cutoverLeaseActive
        )
        XCTAssertEqual(recorder.snapshots[2].sqliteResult, SQLITE_OK)
        XCTAssertNil(recorder.snapshots[2].legacyResult)
        XCTAssertNoThrow(try fixture.useLegacyAuthority())
    }

    func testFinalFixedPointProofUsesRetainedRunVerificationAndWriterDomain()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "fixed-point"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquire()

        let proof = try lease.verifyFinalFixedPoint(
            inventory: try fixture.emptyInventory(),
            context: try fixture.context(generation: 41),
            report: try fixture.exactReport()
        )

        XCTAssertEqual(proof.runID, fixture.token.layout.runID)
        XCTAssertEqual(proof.managedTargetIntegrityGeneration, 41)
        XCTAssertEqual(proof.sqliteEvidence, lease.sqliteEvidence)
        XCTAssertFalse(proof.isCutoverEligible)
        XCTAssertFalse((proof as Any) is any Encodable)
        XCTAssertFalse((proof as Any) is any Decodable)
        XCTAssertNoThrow(try proof.revalidateHeldBoundary())
        XCTAssertThrowsError(try fixture.useLegacyAuthority()) { error in
            guard case JournalRepositoryLockError.cutoverLeaseActive = error
            else {
                return XCTFail("Unexpected legacy-lock error: \(error)")
            }
        }

        try lease.abort()
        XCTAssertNoThrow(try fixture.useLegacyAuthority())
    }

    func testReturnedProofRevalidatesRetainedSQLiteSnapshot() throws {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "proof-sqlite-revalidation"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquire()
        defer { try? lease.abort() }
        let proof = try lease.verifyFinalFixedPoint(
            inventory: try fixture.emptyInventory(),
            context: try fixture.context(generation: 45),
            report: try fixture.exactReport()
        )
        try fixture.replaceSQLiteSidecar(suffix: "-wal")

        XCTAssertThrowsError(try proof.revalidateHeldBoundary()) { error in
            guard case JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeSidecar = error else {
                return XCTFail(
                    "Unexpected retained SQLite proof error: \(error)"
                )
            }
        }
    }

    func testReturnedProofRevalidatesRetainedHighWaterBoundary() throws {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "proof-high-water-revalidation"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquire()
        defer { try? lease.abort() }
        let proof = try lease.verifyFinalFixedPoint(
            inventory: try fixture.emptyInventory(),
            context: try fixture.context(generation: 46),
            report: try fixture.exactReport()
        )
        fixture.corruptProtectedHighWaterMirror()

        XCTAssertThrowsError(try proof.revalidateHeldBoundary()) { error in
            guard case JournalRepositoryLockError.legacyAuthorityUnavailable =
                error else {
                return XCTFail(
                    "Unexpected retained high-water proof error: \(error)"
                )
            }
        }
    }

    func testDroppingUnresolvedLeaseAbortsSQLiteAndPoisonsLegacyLock() throws {
        let fixture = try ManagedAuthorityDualLeaseFixture(label: "drop")
        defer { fixture.remove() }
        var lease: JournalManagedAuthorityFixtureDualLease? =
            try fixture.acquire()
        weak let weakLease = lease

        XCTAssertEqual(try fixture.independentSQLiteWrite(), SQLITE_BUSY)
        lease = nil

        XCTAssertNil(weakLease)
        XCTAssertEqual(try fixture.independentSQLiteWrite(), SQLITE_OK)
        XCTAssertThrowsError(try fixture.useLegacyAuthority()) { error in
            guard case JournalRepositoryLockError
                .unavailableAfterIndeterminateRelease = error else {
                return XCTFail("Unexpected poisoned-lock error: \(error)")
            }
        }
    }

    func testDroppingUnresolvedLeasePoisonsImmediatelyWhenProofRetainsWriter()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "drop-retained-proof"
        )
        defer { fixture.remove() }
        var lease: JournalManagedAuthorityFixtureDualLease? =
            try fixture.acquire()
        let proof = try lease!.verifyFinalFixedPoint(
            inventory: try fixture.emptyInventory(),
            context: try fixture.context(generation: 42),
            report: try fixture.exactReport()
        )

        lease = nil

        XCTAssertEqual(try fixture.independentSQLiteWrite(), SQLITE_OK)
        XCTAssertThrowsError(try fixture.useLegacyAuthority()) { error in
            guard case JournalRepositoryLockError
                .unavailableAfterIndeterminateRelease = error else {
                return XCTFail("Unexpected retained-proof error: \(error)")
            }
        }
        withExtendedLifetime(proof) {}
    }

    func testLifecycleObserverCanQueryDispositionWithoutWaitingForStateLock()
        throws
    {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "observer-reentrant"
        )
        defer { fixture.remove() }
        let holder = ManagedAuthorityDualLeaseWeakHolder()
        let probe = ManagedAuthorityDualLeaseReentrancyProbe()
        let lease = try fixture.acquire(lifecycleObserver: { event in
            guard event == .sqliteLeaseAbortedBeforeWriterRelease else {
                return
            }
            DispatchQueue.global().async {
                _ = holder.value?.disposition
                probe.queryFinished.signal()
            }
            probe.completedInsideObserver =
                probe.queryFinished.wait(timeout: .now() + 0.25)
                    == .success
        })
        holder.value = lease

        try lease.abort()

        XCTAssertTrue(
            probe.completedInsideObserver,
            "The lifecycle callback ran while the dual-lease state lock was held."
        )
        if !probe.completedInsideObserver {
            XCTAssertEqual(
                probe.queryFinished.wait(timeout: .now() + 1),
                .success,
                "The bounded reentrant query remained hung after abort returned."
            )
        }
    }

    func testSQLiteSidecarDriftRejectsFixedPointBeforeReturningProof() throws {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "sqlite-drift"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquire()
        defer { try? lease.abort() }
        try fixture.replaceSQLiteSidecar(suffix: "-wal")

        XCTAssertThrowsError(
            try lease.verifyFinalFixedPoint(
                inventory: try fixture.emptyInventory(),
                context: try fixture.context(generation: 43),
                report: try fixture.exactReport()
            )
        ) { error in
            guard case JournalManagedAuthoritySQLiteSnapshotLeaseError
                .unsafeSidecar = error else {
                return XCTFail("Unexpected SQLite drift error: \(error)")
            }
        }
    }

    func testHighWaterDriftRejectsRetainedWriterBoundary() throws {
        let fixture = try ManagedAuthorityDualLeaseFixture(
            label: "high-water-drift"
        )
        defer { fixture.remove() }
        let lease = try fixture.acquire()
        defer { try? lease.abort() }
        fixture.corruptProtectedHighWaterMirror()

        XCTAssertThrowsError(
            try lease.verifyFinalFixedPoint(
                inventory: try fixture.emptyInventory(),
                context: try fixture.context(generation: 44),
                report: try fixture.exactReport()
            )
        ) { error in
            guard case JournalRepositoryLockError.legacyAuthorityUnavailable =
                error else {
                return XCTFail("Unexpected high-water error: \(error)")
            }
        }
    }
}

private enum ManagedAuthorityDualLeaseTestError: Error {
    case injected
}

private enum ManagedAuthorityDualLeaseLegacyResult: Equatable {
    case cutoverLeaseActive
    case unavailableAfterIndeterminateRelease
    case other
}

private final class ManagedAuthorityDualLeaseWeakHolder:
    @unchecked Sendable
{
    private let lock = NSLock()
    private weak var storage: JournalManagedAuthorityFixtureDualLease?

    var value: JournalManagedAuthorityFixtureDualLease? {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class ManagedAuthorityDualLeaseReentrancyProbe:
    @unchecked Sendable
{
    let queryFinished = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var storage = false

    var completedInsideObserver: Bool {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }
}

private final class ManagedAuthorityDualLeaseLifecycleRecorder:
    @unchecked Sendable
{
    struct Snapshot {
        let event: JournalManagedAuthorityFixtureDualLeaseLifecycleEvent
        let sqliteResult: Int32?
        let legacyResult: ManagedAuthorityDualLeaseLegacyResult?
    }

    private let lock = NSLock()
    private var storage: [Snapshot] = []

    var snapshots: [Snapshot] {
        lock.withLock { storage }
    }

    func append(
        _ event: JournalManagedAuthorityFixtureDualLeaseLifecycleEvent,
        sqliteResult: Int32?,
        legacyResult: ManagedAuthorityDualLeaseLegacyResult?
    ) {
        lock.withLock {
            storage.append(
                Snapshot(
                    event: event,
                    sqliteResult: sqliteResult,
                    legacyResult: legacyResult
                )
            )
        }
    }
}

private final class ManagedAuthorityDualLeaseFixture:
    @unchecked Sendable
{
    let issuer: JournalTaskOwnedFixtureRunFactory
    let token: JournalTaskOwnedFixtureRunToken
    let rootID: JournalRootID
    let repositoryLock: JournalRepositoryLock

    private let protectedMirror = ManagedAuthorityDualLeaseMirror()
    private let keychainMirror = ManagedAuthorityDualLeaseMirror()

    init(label: String) throws {
        issuer = try JournalTaskOwnedFixtureRunFactory
            .makeFreshTaskOwnedIssuer()
        token = try issuer.allocateSyntheticRun()
        rootID = JournalRootID(
            identityMaterial:
                "task-owned-dual-lease-\(label)-\(token.layout.runID)"
        )
        let ledger = JournalManagedAuthorityHighWaterLedger(
            rootID: rootID,
            protectedStorageMirror: protectedMirror,
            keychainMirror: keychainMirror
        )
        _ = try ledger.confirmLegacyAuthority(
            JournalLegacyAuthorityVerification(
                rootID: rootID,
                writerRegistryGenerationDigest: Self.digest("writer"),
                accountScopeDigest: Self.digest("account"),
                rootFingerprint: Self.digest("legacy-root"),
                minimumWriterBuild: 76,
                writerProtocolVersion: .branchSnapshotV4
            )
        )
        repositoryLock = try JournalRepositoryLock(
            rootURL: token.layout.legacyRootURL,
            recoveryRootURL: token.layout.recoveryRootURL,
            authorityHighWaterLedger: ledger
        )
        try Self.withDatabase(
            at: token.layout.databaseURL,
            flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        ) { database in
            guard sqlite3_exec(
                database,
                "PRAGMA journal_mode = WAL",
                nil,
                nil,
                nil
            ) == SQLITE_OK else {
                throw ManagedAuthorityDualLeaseTestError.injected
            }
            guard sqlite3_exec(
                database,
                """
                CREATE TABLE journal_scope (
                    namespace_id TEXT PRIMARY KEY NOT NULL,
                    singleton_key INTEGER NOT NULL UNIQUE
                        CHECK (singleton_key = 1),
                    local_store_id TEXT NOT NULL UNIQUE,
                    authority_mode INTEGER NOT NULL,
                    migration_epoch TEXT NOT NULL,
                    updated_at_ms INTEGER NOT NULL
                ) WITHOUT ROWID
                """,
                nil,
                nil,
                nil
            ) == SQLITE_OK else {
                throw ManagedAuthorityDualLeaseTestError.injected
            }
            try Self.executePrepared(
                database,
                """
                INSERT INTO journal_scope (
                    namespace_id, singleton_key, local_store_id,
                    authority_mode, migration_epoch, updated_at_ms
                ) VALUES (?, 1, ?, ?, ?, 0)
                """,
                textBindings: [
                    String(repeating: "a", count: 64),
                    "dual-lease-store-v1",
                    String(
                        JournalManagedLocalAuthorityMode
                            .legacyFilePrimary.sqliteCode
                    ),
                    String(repeating: "b", count: 64),
                ]
            )
            guard sqlite3_exec(
                database,
                """
                CREATE TABLE parity_probe (
                    id INTEGER PRIMARY KEY,
                    value TEXT NOT NULL
                )
                """,
                nil,
                nil,
                nil
            ) == SQLITE_OK else {
                throw ManagedAuthorityDualLeaseTestError.injected
            }
            guard sqlite3_exec(
                database,
                "INSERT INTO parity_probe (id, value) VALUES (1, 'baseline')",
                nil,
                nil,
                nil
            ) == SQLITE_OK else {
                throw ManagedAuthorityDualLeaseTestError.injected
            }
        }
    }

    func acquire(
        faultInjector:
            JournalManagedAuthorityFixtureDualLease.FaultInjector? = nil,
        lifecycleObserver:
            JournalManagedAuthorityFixtureDualLease.LifecycleObserver? = nil
    ) throws -> JournalManagedAuthorityFixtureDualLease {
        try JournalManagedAuthorityFixtureDualLease.acquireTaskOwned(
            fixtureRunToken: token,
            repositoryLock: repositoryLock,
            authorityRootID: rootID,
            maximumSnapshotBytes: 8 * 1_024 * 1_024,
            faultInjector: faultInjector,
            lifecycleObserver: lifecycleObserver
        )
    }

    func useLegacyAuthority() throws {
        _ = try repositoryLock.withLock { true }
    }

    func legacyAccessError() -> ManagedAuthorityDualLeaseLegacyResult? {
        do {
            try useLegacyAuthority()
            return nil
        } catch {
            switch error {
            case JournalRepositoryLockError.cutoverLeaseActive:
                return .cutoverLeaseActive
            case JournalRepositoryLockError
                .unavailableAfterIndeterminateRelease:
                return .unavailableAfterIndeterminateRelease
            default:
                return .other
            }
        }
    }

    func independentSQLiteWrite() throws -> Int32 {
        try Self.withDatabaseResult(
            at: token.layout.databaseURL,
            flags: SQLITE_OPEN_READWRITE
        ) { database in
            sqlite3_busy_timeout(database, 0)
            let begin = sqlite3_exec(
                database,
                "BEGIN IMMEDIATE",
                nil,
                nil,
                nil
            )
            guard begin == SQLITE_OK else { return begin & 0xFF }
            let write = sqlite3_exec(
                database,
                """
                INSERT OR REPLACE INTO parity_probe (id, value)
                VALUES (2, 'independent')
                """,
                nil,
                nil,
                nil
            )
            _ = sqlite3_exec(
                database,
                write == SQLITE_OK ? "COMMIT" : "ROLLBACK",
                nil,
                nil,
                nil
            )
            return write & 0xFF
        }
    }

    func replaceSQLiteSidecar(suffix: String) throws {
        let sidecarURL = URL(
            fileURLWithPath: token.layout.databaseURL.path + suffix
        )
        let displacedURL = token.layout.artifactsRootURL
            .appendingPathComponent(
                "displaced\(suffix)",
                isDirectory: false
            )
        try FileManager.default.moveItem(
            at: sidecarURL,
            to: displacedURL
        )
        try Data("replacement-sidecar".utf8).write(
            to: sidecarURL,
            options: .withoutOverwriting
        )
    }

    func corruptProtectedHighWaterMirror() {
        protectedMirror.replace(with: Data("corrupt-high-water".utf8))
    }

    func emptyInventory() throws -> JournalLegacyValidatedInventory {
        try JournalLegacyValidatedInventory.freeze(
            branchEvents: [],
            exactPairCandidates: [],
            quarantineEvidence: [],
            drafts: [],
            canonicalDivergences: []
        )
    }

    func exactReport() throws -> JournalLegacyParityReport {
        try JournalLegacyParityReport(
            measurements: JournalLegacyParityDimension.allCases.map {
                let digest = Self.digest("exact-\($0.rawValue)")
                return try JournalLegacyParityMeasurement(
                    dimension: $0,
                    sourceCount: 0,
                    targetCount: 0,
                    sourceDigest: digest,
                    targetDigest: digest,
                    status: .exact
                )
            }
        )
    }

    func context(generation: Int64) throws
        -> JournalLegacyParityScanContext
    {
        try JournalLegacyParityScanContext(
            namespaceID: Self.digest("namespace"),
            migrationEpochDigest: Self.digest("epoch"),
            frozenManifestDigest: Self.digest("manifest"),
            managedTargetIntegrityGeneration: generation
        )
    }

    func remove() {
        issuer.removeTaskOwnedIssuer()
    }

    private static func withDatabase(
        at url: URL,
        flags: Int32,
        operation: (OpaquePointer) throws -> Void
    ) throws {
        try withDatabaseResult(at: url, flags: flags) { database in
            try operation(database)
        }
    }

    private static func withDatabaseResult<T>(
        at url: URL,
        flags: Int32,
        operation: (OpaquePointer) throws -> T
    ) throws -> T {
        var database: OpaquePointer?
        let open = sqlite3_open_v2(
            url.path,
            &database,
            flags | SQLITE_OPEN_FULLMUTEX,
            nil
        )
        guard open == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw ManagedAuthorityDualLeaseTestError.injected
        }
        defer { sqlite3_close_v2(database) }
        return try operation(database)
    }

    private static func executePrepared(
        _ database: OpaquePointer,
        _ sql: String,
        textBindings: [String]
    ) throws {
        var statement: OpaquePointer?
        let prepare = sqlite3_prepare_v2(
            database,
            sql,
            -1,
            &statement,
            nil
        )
        guard prepare == SQLITE_OK, let statement else {
            throw ManagedAuthorityDualLeaseTestError.injected
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in textBindings.enumerated() {
            let result = value.withCString {
                sqlite3_bind_text(
                    statement,
                    Int32(offset + 1),
                    $0,
                    -1,
                    unsafeBitCast(-1, to: sqlite3_destructor_type.self)
                )
            }
            guard result == SQLITE_OK else {
                throw ManagedAuthorityDualLeaseTestError.injected
            }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw ManagedAuthorityDualLeaseTestError.injected
        }
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

private final class ManagedAuthorityDualLeaseMirror:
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

    func replace(with data: Data) {
        lock.withLock { storage = data }
    }
}
