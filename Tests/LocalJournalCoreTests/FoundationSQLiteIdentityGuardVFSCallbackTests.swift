import Darwin
import Foundation
import LocalJournalSQLiteIdentityGuard
import SQLite3
import XCTest

final class FoundationSQLiteIdentityGuardVFSCallbackTests: XCTestCase {
    func testNormalMappingWorksWithAndWithoutExternalKeeper() throws {
        for keepExternalKeeper in [true, false] {
            let fixture = try SQLiteIdentityGuardCallbackFixture(
                keepExternalKeeper: keepExternalKeeper
            )
            defer { fixture.remove() }

            let database = try fixture.openGuardedDatabase()
            XCTAssertEqual(
                sqlite3_exec(
                    database,
                    "SELECT count(*) FROM t",
                    nil,
                    nil,
                    nil
                ),
                SQLITE_OK
            )
            XCTAssertEqual(
                LJSQLiteIdentityGuardValidate(fixture.guardPointer, 1),
                LJSQLiteIdentityGuardResultOK
            )
            let observation = LJSQLiteIdentityGuardGetObservation(
                fixture.guardPointer
            )
            XCTAssertEqual(observation.mainOpenCount, 1)
            XCTAssertEqual(observation.walOpenCount, 1)
            XCTAssertGreaterThanOrEqual(observation.mainShmMapCount, 1)
            XCTAssertEqual(observation.unexpectedDeleteCount, 0)

            XCTAssertEqual(fixture.closeGuardedDatabase(), SQLITE_OK)
            let destruction = fixture.destroyGuard()
            XCTAssertEqual(destruction.cleanup, LJSQLiteIdentityGuardResultOK)
            XCTAssertEqual(
                destruction.finalSafety,
                LJSQLiteIdentityGuardResultOK
            )
        }
    }

    func testPreheldStaleSHMObjectIsRejected() throws {
        let fixture = try SQLiteIdentityGuardCallbackFixture(
            keepExternalKeeper: true
        )
        defer { fixture.remove() }
        try fixture.replaceSHMWithByteIdenticalNewInode()

        var guardPointer: OpaquePointer?
        let result = fixture.createGuard(&guardPointer)
        XCTAssertEqual(result, LJSQLiteIdentityGuardResultUnsafeSHM)
        XCTAssertNil(guardPointer)
    }

    func testOutOfPrewarmedSHMExtentFailsClosedWithoutObservation() throws {
        let fixture = try SQLiteIdentityGuardCallbackFixture(
            keepExternalKeeper: false
        )
        defer { fixture.remove() }
        let database = try fixture.openGuardedDatabase()
        XCTAssertEqual(
            sqlite3_exec(
                database,
                "SELECT count(*) FROM t",
                nil,
                nil,
                nil
            ),
            SQLITE_OK
        )
        let before = LJSQLiteIdentityGuardGetObservation(
            fixture.guardPointer
        )

        var file: UnsafeMutablePointer<sqlite3_file>?
        XCTAssertEqual(
            sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_FILE_POINTER,
                &file
            ),
            SQLITE_OK
        )
        let methods = try XCTUnwrap(file?.pointee.pMethods)
        let shmMap = try XCTUnwrap(methods.pointee.xShmMap)
        var mapping = UnsafeMutableRawPointer(bitPattern: 1)
        XCTAssertEqual(
            shmMap(file, 1, 32 * 1_024, 1, &mapping),
            Int32(SQLITE_IOERR | (21 << 8))
        )
        XCTAssertNil(mapping)
        let after = LJSQLiteIdentityGuardGetObservation(
            fixture.guardPointer
        )
        XCTAssertEqual(after.mainShmMapCount, before.mainShmMapCount)
        XCTAssertEqual(
            LJSQLiteIdentityGuardValidate(fixture.guardPointer, 0),
            LJSQLiteIdentityGuardResultUnsafeSHM
        )

        XCTAssertEqual(fixture.closeGuardedDatabase(), SQLITE_OK)
        let destruction = fixture.destroyGuard()
        XCTAssertEqual(destruction.cleanup, LJSQLiteIdentityGuardResultOK)
        XCTAssertEqual(
            destruction.finalSafety,
            LJSQLiteIdentityGuardResultUnsafeSHM
        )
    }

    func testFirstFailureSurvivesLaterCloseMutationAndCleanup() throws {
        let fixture = try SQLiteIdentityGuardCallbackFixture(
            keepExternalKeeper: true
        )
        defer { fixture.remove() }
        let database = try fixture.openGuardedDatabase()
        XCTAssertEqual(
            sqlite3_exec(
                database,
                "SELECT count(*) FROM t",
                nil,
                nil,
                nil
            ),
            SQLITE_OK
        )
        var file: UnsafeMutablePointer<sqlite3_file>?
        XCTAssertEqual(
            sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_FILE_POINTER,
                &file
            ),
            SQLITE_OK
        )
        let methods = try XCTUnwrap(file?.pointee.pMethods)
        let shmMap = try XCTUnwrap(methods.pointee.xShmMap)
        var mapping = UnsafeMutableRawPointer(bitPattern: 1)
        XCTAssertEqual(
            shmMap(file, 1, 32 * 1_024, 1, &mapping),
            Int32(SQLITE_IOERR | (21 << 8))
        )
        XCTAssertNil(mapping)
        LJSQLiteIdentityGuardSetPostCloseMutationForTesting(
            fixture.guardPointer,
            LJSQLiteIdentityGuardPostSyncMutationMain
        )
        XCTAssertEqual(
            LJSQLiteIdentityGuardValidate(fixture.guardPointer, 0),
            LJSQLiteIdentityGuardResultUnsafeSHM
        )
        XCTAssertEqual(fixture.closeGuardedDatabase(), SQLITE_OK)
        let destruction = fixture.destroyGuard()
        XCTAssertEqual(destruction.cleanup, LJSQLiteIdentityGuardResultOK)
        XCTAssertEqual(
            destruction.finalSafety,
            LJSQLiteIdentityGuardResultUnsafeSHM
        )
    }

    func testSemanticEscapeControlsAndSystemCallMutationAreDenied() throws {
        let fixture = try SQLiteIdentityGuardCallbackFixture(
            keepExternalKeeper: false
        )
        defer { fixture.remove() }
        let database = try fixture.openGuardedDatabase()

        var ignored: Int32 = 0
        XCTAssertEqual(
            sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_NULL_IO,
                &ignored
            ),
            SQLITE_NOTFOUND
        )
        XCTAssertEqual(
            sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_SET_LOCKPROXYFILE,
                nil
            ),
            SQLITE_NOTFOUND
        )
        var persistentWAL: Int32 = 1
        XCTAssertEqual(
            sqlite3_file_control(
                database,
                "main",
                SQLITE_FCNTL_PERSIST_WAL,
                &persistentWAL
            ),
            SQLITE_OK
        )

        let vfs = try XCTUnwrap(
            sqlite3_vfs_find(LJSQLiteIdentityGuardVFSName(fixture.guardPointer))
        )
        let getSystemCall = try XCTUnwrap(vfs.pointee.xGetSystemCall)
        let setSystemCall = try XCTUnwrap(vfs.pointee.xSetSystemCall)
        let openCall = getSystemCall(vfs, "open")
        let closeBefore = getSystemCall(vfs, "close")
        XCTAssertNotNil(openCall)
        XCTAssertNotNil(closeBefore)
        XCTAssertEqual(
            setSystemCall(vfs, "close", openCall),
            SQLITE_NOTFOUND
        )
        let closeAfter = getSystemCall(vfs, "close")
        XCTAssertEqual(
            unsafeBitCast(closeAfter, to: UInt.self),
            unsafeBitCast(closeBefore, to: UInt.self)
        )
        XCTAssertEqual(
            LJSQLiteIdentityGuardValidate(fixture.guardPointer, 0),
            LJSQLiteIdentityGuardResultOK
        )

        XCTAssertEqual(fixture.closeGuardedDatabase(), SQLITE_OK)
        let destruction = fixture.destroyGuard()
        XCTAssertEqual(destruction.cleanup, LJSQLiteIdentityGuardResultOK)
        XCTAssertEqual(
            destruction.finalSafety,
            LJSQLiteIdentityGuardResultOK
        )
    }
}

private final class SQLiteIdentityGuardCallbackFixture {
    let rootURL: URL
    let databaseURL: URL
    private let issuerComponent = "issuer"
    private let runsComponent = "runs"
    private let runComponent = "run"
    private let managedComponent = "managed"
    private let databaseComponent = "journal.sqlite"
    private var externalKeeper: OpaquePointer?
    private var guardedDatabase: OpaquePointer?
    private(set) var guardPointer: OpaquePointer?

    init(keepExternalKeeper: Bool) throws {
        let temporaryPath = FileManager.default.temporaryDirectory.path
        let resolvedTemporaryPath = temporaryPath.withCString {
            realpath($0, nil)
        }
        guard let resolvedTemporaryPath else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { free(resolvedTemporaryPath) }
        let temporaryRoot = URL(
            fileURLWithPath: String(cString: resolvedTemporaryPath),
            isDirectory: true
        )
        rootURL = temporaryRoot.appendingPathComponent(
            "lj-c-vfs-\(UUID().uuidString)",
            isDirectory: true
        )
        let issuerURL = rootURL.appendingPathComponent(
            issuerComponent,
            isDirectory: true
        )
        let runsURL = issuerURL.appendingPathComponent(
            runsComponent,
            isDirectory: true
        )
        let runURL = runsURL.appendingPathComponent(
            runComponent,
            isDirectory: true
        )
        let managedURL = runURL.appendingPathComponent(
            managedComponent,
            isDirectory: true
        )
        databaseURL = managedURL.appendingPathComponent(databaseComponent)
        for directory in [rootURL, issuerURL, runsURL, runURL, managedURL] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false
            )
            guard chmod(directory.path, S_IRWXU) == 0 else {
                throw CocoaError(.fileWriteNoPermission)
            }
        }

        var seed: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &seed,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
                | SQLITE_OPEN_FULLMUTEX | SQLITE_OPEN_EXRESCODE,
            nil
        ) == SQLITE_OK, let seed else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            try Self.execute(
                seed,
                """
                PRAGMA journal_mode = WAL;
                PRAGMA wal_autocheckpoint = 0;
                CREATE TABLE t (
                    id INTEGER PRIMARY KEY,
                    value TEXT NOT NULL DEFAULT 'seed'
                );
                INSERT INTO t(id, value) VALUES(1, 'seed');
                SELECT count(*) FROM t;
                """
            )
            var persistentWAL: Int32 = 1
            guard sqlite3_file_control(
                seed,
                "main",
                SQLITE_FCNTL_PERSIST_WAL,
                &persistentWAL
            ) == SQLITE_OK else {
                throw CocoaError(.fileWriteUnknown)
            }
            if keepExternalKeeper {
                externalKeeper = seed
            } else {
                guard sqlite3_close_v2(seed) == SQLITE_OK else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        } catch {
            sqlite3_close_v2(seed)
            throw error
        }
    }

    func createGuard(_ output: inout OpaquePointer?)
        -> LJSQLiteIdentityGuardResult
    {
        rootURL.path.withCString { root in
            issuerComponent.withCString { issuer in
                runsComponent.withCString { runs in
                    runComponent.withCString { run in
                        managedComponent.withCString { managed in
                            databaseComponent.withCString { database in
                                LJSQLiteIdentityGuardCreate(
                                    root,
                                    issuer,
                                    runs,
                                    run,
                                    managed,
                                    database,
                                    &output
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    func openGuardedDatabase() throws -> OpaquePointer {
        if guardPointer == nil {
            var created: OpaquePointer?
            let result = createGuard(&created)
            guard result == LJSQLiteIdentityGuardResultOK,
                  let created else {
                throw CocoaError(.fileReadUnknown)
            }
            guardPointer = created
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2(
            databaseURL.path,
            &database,
            SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
                | SQLITE_OPEN_EXRESCODE | SQLITE_OPEN_NOFOLLOW,
            LJSQLiteIdentityGuardVFSName(guardPointer)
        ) == SQLITE_OK, let database else {
            if let database { sqlite3_close_v2(database) }
            throw CocoaError(.fileReadUnknown)
        }
        guardedDatabase = database
        return database
    }

    func closeGuardedDatabase() -> Int32 {
        guard let guardedDatabase else { return SQLITE_OK }
        let result = sqlite3_close_v2(guardedDatabase)
        if result == SQLITE_OK {
            self.guardedDatabase = nil
        }
        return result
    }

    func destroyGuard() -> (
        cleanup: LJSQLiteIdentityGuardResult,
        finalSafety: LJSQLiteIdentityGuardResult
    ) {
        guard let guardPointer else {
            return (
                LJSQLiteIdentityGuardResultOK,
                LJSQLiteIdentityGuardResultOK
            )
        }
        var finalSafety = LJSQLiteIdentityGuardResultOK
        let cleanup = LJSQLiteIdentityGuardDestroy(
            guardPointer,
            &finalSafety
        )
        if cleanup == LJSQLiteIdentityGuardResultOK {
            self.guardPointer = nil
        }
        return (cleanup, finalSafety)
    }

    func replaceSHMWithByteIdenticalNewInode() throws {
        let shmURL = URL(fileURLWithPath: databaseURL.path + "-shm")
        let bytes = try Data(contentsOf: shmURL)
        let displaced = rootURL.appendingPathComponent(
            "displaced-shm",
            isDirectory: false
        )
        try FileManager.default.moveItem(at: shmURL, to: displaced)
        try bytes.write(to: shmURL, options: .withoutOverwriting)
    }

    func remove() {
        _ = closeGuardedDatabase()
        _ = destroyGuard()
        if let externalKeeper {
            _ = sqlite3_close_v2(externalKeeper)
            self.externalKeeper = nil
        }
        try? FileManager.default.removeItem(at: rootURL)
    }

    private static func execute(
        _ database: OpaquePointer,
        _ sql: String
    ) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
