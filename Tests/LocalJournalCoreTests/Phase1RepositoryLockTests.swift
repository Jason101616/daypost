import Foundation
import XCTest
@testable import LocalJournalCore

private enum RepositoryLockTestError: Error {
    case expected
}

private enum RepositoryLockCancellationOutcome: Sendable {
    case cancelled
    case entered
    case unexpected(String)
}

private final class RepositoryLockTestBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        lock.withLock { storage }
    }

    func update(_ body: (inout Value) -> Void) {
        lock.withLock {
            body(&storage)
        }
    }
}

final class Phase1RepositoryLockTests: XCTestCase {
    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalPhase1RepositoryLock-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false
        )
        return root
    }

    private func makeSupportRoot(for root: URL) throws -> URL {
        let repositories = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalPhase1RepositorySupport-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: repositories,
            withIntermediateDirectories: false
        )
        let location = try JournalRepositorySupportLocation(
            rootID: JournalRootID(identityMaterial: root.path),
            repositoriesRootURL: repositories
        )
        return try location.prepare()
    }

    private func waitForFile(at url: URL, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    #if os(macOS)
    private func waitForProcessExit(_ process: Process, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        return !process.isRunning
    }
    #endif

    func testCanonicalRootIdentityAndRecursiveCrossInstanceScope() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let aliasContainer = try makeRoot()
        defer { try? FileManager.default.removeItem(at: aliasContainer) }

        let parentAlias = aliasContainer.appendingPathComponent("parent-alias")
        try FileManager.default.createSymbolicLink(
            at: parentAlias,
            withDestinationURL: root.deletingLastPathComponent()
        )
        let rootThroughAncestorAlias = parentAlias.appendingPathComponent(
            root.lastPathComponent,
            isDirectory: true
        )
        let support = try makeSupportRoot(for: root)
        defer {
            try? FileManager.default.removeItem(
                at: support.deletingLastPathComponent()
            )
        }

        let direct = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let alias = try JournalRepositoryLock(
            rootURL: rootThroughAncestorAlias,
            recoveryRootURL: support
        )
        XCTAssertEqual(direct.rootIdentity, alias.rootIdentity)
        XCTAssertEqual(direct.rootURL, alias.rootURL)
        XCTAssertEqual(
            direct.lockFileURL,
            direct.recoveryRootURL.appendingPathComponent("repository.lock")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".localjournal").path))

        var order: [String] = []
        try direct.withLock {
            order.append("outer")
            try alias.withLock {
                order.append("inner")
            }
            order.append("outer-finished")
        }
        XCTAssertEqual(order, ["outer", "inner", "outer-finished"])
    }

    func testIndependentInstancesSerializeAcrossThreads() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let first = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let second = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let firstEntered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstFinished = DispatchSemaphore(value: 0)
        let secondAttempted = DispatchSemaphore(value: 0)
        let secondEntered = DispatchSemaphore(value: 0)
        let secondFinished = DispatchSemaphore(value: 0)
        let failures = RepositoryLockTestBox<[String]>([])

        DispatchQueue.global(qos: .userInitiated).async {
            defer { firstFinished.signal() }
            do {
                try first.withLock {
                    firstEntered.signal()
                    _ = releaseFirst.wait(timeout: .now() + 5)
                }
            } catch {
                failures.update { $0.append("first: \(error)") }
            }
        }
        XCTAssertEqual(firstEntered.wait(timeout: .now() + 2), .success)

        DispatchQueue.global(qos: .userInitiated).async {
            defer { secondFinished.signal() }
            secondAttempted.signal()
            do {
                try second.withLock {
                    _ = secondEntered.signal()
                }
            } catch {
                failures.update { $0.append("second: \(error)") }
            }
        }
        XCTAssertEqual(secondAttempted.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(
            secondEntered.wait(timeout: .now() + 0.15),
            .timedOut,
            "A second instance entered while the first instance held the root lock."
        )

        releaseFirst.signal()
        XCTAssertEqual(firstFinished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(secondEntered.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(secondFinished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(failures.value, [])
    }

    func testThrowAndWaitingTaskCancellationReleaseTheOutermostLock() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let holder = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let contender = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)

        XCTAssertThrowsError(
            try holder.withLock {
                throw RepositoryLockTestError.expected
            }
        ) { error in
            guard case RepositoryLockTestError.expected = error else {
                return XCTFail("Unexpected scoped error: \(error)")
            }
        }
        XCTAssertNoThrow(try contender.withLock {})

        let holderEntered = DispatchSemaphore(value: 0)
        let releaseHolder = DispatchSemaphore(value: 0)
        let holderFinished = DispatchSemaphore(value: 0)
        let holderFailures = RepositoryLockTestBox<[String]>([])
        DispatchQueue.global(qos: .userInitiated).async {
            defer { holderFinished.signal() }
            do {
                try holder.withLock {
                    holderEntered.signal()
                    _ = releaseHolder.wait(timeout: .now() + 5)
                }
            } catch {
                holderFailures.update { $0.append(String(describing: error)) }
            }
        }
        XCTAssertEqual(holderEntered.wait(timeout: .now() + 2), .success)

        let contenderAttempted = DispatchSemaphore(value: 0)
        let bodyEntered = RepositoryLockTestBox(false)
        let cancelledTask = Task.detached(priority: .userInitiated) { () -> RepositoryLockCancellationOutcome in
            contenderAttempted.signal()
            do {
                try contender.withLock {
                    bodyEntered.update { $0 = true }
                }
                return .entered
            } catch is CancellationError {
                return .cancelled
            } catch {
                return .unexpected(String(describing: error))
            }
        }
        XCTAssertEqual(contenderAttempted.wait(timeout: .now() + 2), .success)
        try await Task.sleep(nanoseconds: 50_000_000)
        cancelledTask.cancel()
        releaseHolder.signal()

        let cancellationOutcome = await cancelledTask.value
        guard case .cancelled = cancellationOutcome else {
            return XCTFail("Waiting cancellation outcome was \(cancellationOutcome)")
        }
        XCTAssertFalse(bodyEntered.value)
        XCTAssertEqual(holderFinished.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(holderFailures.value, [])
        XCTAssertNoThrow(try contender.withLock {})
    }

    func testSubprocessCannotEnterUntilParentReleasesFlock() throws {
        #if os(macOS)
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let lock = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let attemptedURL = root.appendingPathComponent("child-attempted")
        let enteredURL = root.appendingPathComponent("child-entered")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-c",
            """
            import ctypes, fcntl, os, sys
            # XCTest invokes this scenario at user-initiated QoS. Match the
            # helper thread to the waiter so Thread Performance Checker does
            # not report the intentional flock handoff as priority inversion.
            QOS_CLASS_USER_INITIATED = 0x19
            qos_result = ctypes.CDLL(None).pthread_set_qos_class_self_np(
                QOS_CLASS_USER_INITIATED, 0
            )
            if qos_result != 0:
                raise OSError(qos_result, "could not set helper QoS")
            descriptor = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
            with open(sys.argv[2], "wb") as marker:
                marker.write(b"attempted")
                marker.flush()
                os.fsync(marker.fileno())
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            with open(sys.argv[3], "wb") as marker:
                marker.write(b"entered")
                marker.flush()
                os.fsync(marker.fileno())
            fcntl.flock(descriptor, fcntl.LOCK_UN)
            os.close(descriptor)
            """,
            lock.lockFileURL.path,
            attemptedURL.path,
            enteredURL.path,
        ]
        defer {
            if process.isRunning {
                process.terminate()
            }
        }

        try lock.withLock {
            // Opening and recursively using another instance must reuse the
            // process-lifetime descriptor without dropping the outer flock
            // when its redundant candidate descriptor is closed.
            let nestedInstance = try JournalRepositoryLock(
                rootURL: root,
                recoveryRootURL: support
            )
            try nestedInstance.withLock {}
            try process.run()
            XCTAssertTrue(
                waitForFile(at: attemptedURL, timeout: 2),
                "Subprocess did not reach its flock acquisition."
            )
            Thread.sleep(forTimeInterval: 0.15)
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: enteredURL.path),
                "Subprocess acquired the same flock before the parent released it."
            )
            XCTAssertTrue(process.isRunning)
        }

        XCTAssertTrue(
            waitForProcessExit(process, timeout: 2),
            "Subprocess remained blocked after the parent released flock."
        )
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: enteredURL.path))
        #else
        // iOS/iPadOS cannot launch subprocesses. Keep this manifest entry on
        // every platform and exercise the same process-local descriptor reuse
        // invariant; the macOS branch above owns the cross-process flock proof.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let outer = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let nested = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        var entered = false
        try outer.withLock {
            try nested.withLock {
                entered = true
            }
        }
        XCTAssertTrue(entered)
        #endif
    }

    func testSymlinkNonregularHardLinkAndRootEscapeAnchorsFailClosed() throws {
        let realRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: realRoot) }
        let realSupport = try makeSupportRoot(for: realRoot)
        defer { try? FileManager.default.removeItem(at: realSupport.deletingLastPathComponent()) }
        let linkContainer = try makeRoot()
        defer { try? FileManager.default.removeItem(at: linkContainer) }
        let rootLink = linkContainer.appendingPathComponent("root-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: rootLink,
            withDestinationURL: realRoot
        )
        XCTAssertThrowsError(
            try JournalRepositoryLock(rootURL: rootLink, recoveryRootURL: realSupport)
        )

        let rootFile = linkContainer.appendingPathComponent("root-file")
        try Data("not a root".utf8).write(to: rootFile)
        XCTAssertThrowsError(
            try JournalRepositoryLock(rootURL: rootFile, recoveryRootURL: realSupport)
        )

        let outside = try makeRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        let supportLink = linkContainer.appendingPathComponent(
            "support-link",
            isDirectory: true
        )
        try FileManager.default.createSymbolicLink(
            at: supportLink,
            withDestinationURL: outside
        )
        XCTAssertThrowsError(
            try JournalRepositoryLock(rootURL: realRoot, recoveryRootURL: supportLink)
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: outside.appendingPathComponent("repository.lock").path
            )
        )

        let symlinkLockRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: symlinkLockRoot) }
        let symlinkSupport = try makeSupportRoot(for: symlinkLockRoot)
        defer { try? FileManager.default.removeItem(at: symlinkSupport.deletingLastPathComponent()) }
        let sentinel = outside.appendingPathComponent("sentinel")
        try Data("sentinel".utf8).write(to: sentinel)
        try FileManager.default.createSymbolicLink(
            at: symlinkSupport.appendingPathComponent("repository.lock"),
            withDestinationURL: sentinel
        )
        XCTAssertThrowsError(
            try JournalRepositoryLock(
                rootURL: symlinkLockRoot,
                recoveryRootURL: symlinkSupport
            )
        )
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("sentinel".utf8))

        let directoryLockRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: directoryLockRoot) }
        let directorySupport = try makeSupportRoot(for: directoryLockRoot)
        defer { try? FileManager.default.removeItem(at: directorySupport.deletingLastPathComponent()) }
        let directoryLock = directorySupport.appendingPathComponent(
            "repository.lock",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: directoryLock,
            withIntermediateDirectories: false
        )
        XCTAssertThrowsError(
            try JournalRepositoryLock(
                rootURL: directoryLockRoot,
                recoveryRootURL: directorySupport
            )
        )

        let hardLinkRoot = try makeRoot()
        defer { try? FileManager.default.removeItem(at: hardLinkRoot) }
        let hardLinkSupport = try makeSupportRoot(for: hardLinkRoot)
        defer { try? FileManager.default.removeItem(at: hardLinkSupport.deletingLastPathComponent()) }
        let hardLinkSource = outside.appendingPathComponent("hard-link-source")
        try Data().write(to: hardLinkSource)
        try FileManager.default.linkItem(
            at: hardLinkSource,
            to: hardLinkSupport.appendingPathComponent("repository.lock")
        )
        XCTAssertThrowsError(
            try JournalRepositoryLock(
                rootURL: hardLinkRoot,
                recoveryRootURL: hardLinkSupport
            )
        )
    }

    func testLockPathReplacementAfterInitializationFailsClosed() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = try makeRoot()
        defer { try? FileManager.default.removeItem(at: outside) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let lock = try JournalRepositoryLock(rootURL: root, recoveryRootURL: support)
        let sentinel = outside.appendingPathComponent("replacement-sentinel")
        try Data("unchanged".utf8).write(to: sentinel)

        try FileManager.default.removeItem(at: lock.lockFileURL)
        try FileManager.default.createSymbolicLink(
            at: lock.lockFileURL,
            withDestinationURL: sentinel
        )
        XCTAssertThrowsError(try lock.withLock {})
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("unchanged".utf8))
    }

    func testDifferentSupportDirectoryForSameRootFailsClosedWithoutJournalMetadata() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstSupport = try makeSupportRoot(for: root)
        let secondSupport = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: firstSupport.deletingLastPathComponent()) }
        defer { try? FileManager.default.removeItem(at: secondSupport.deletingLastPathComponent()) }

        _ = try JournalRepositoryLock(rootURL: root, recoveryRootURL: firstSupport)
        XCTAssertThrowsError(
            try JournalRepositoryLock(rootURL: root, recoveryRootURL: secondSupport)
        ) { error in
            guard case JournalRepositoryLockError.supportLocationConflict = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".localjournal").path)
        )
    }

    func testRecreatedRootIncarnationDoesNotAliasRetainedLockRegistryState() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstSupport = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: firstSupport.deletingLastPathComponent()) }
        let original = try JournalRepositoryLock(
            rootURL: root,
            recoveryRootURL: firstSupport
        )

        try FileManager.default.removeItem(at: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let secondSupport = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: secondSupport.deletingLastPathComponent()) }
        let replacement = try JournalRepositoryLock(
            rootURL: root,
            recoveryRootURL: secondSupport
        )

        XCTAssertThrowsError(try original.withLock {}) { error in
            guard case JournalRepositoryLockError.identityChanged = error else {
                return XCTFail("Original root incarnation did not fail closed: \(error)")
            }
        }
        XCTAssertNoThrow(try replacement.withLock {})
    }

    func testIndeterminateUnlockPoisonsSharedStateBeforeAnyFutureBody() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let bodyCalls = RepositoryLockTestBox(0)
        let unlockCalls = RepositoryLockTestBox(0)
        let lock = try JournalRepositoryLock(
            rootURL: root,
            recoveryRootURL: support,
            beforeUnlock: {
                unlockCalls.update { $0 += 1 }
                throw RepositoryLockTestError.expected
            }
        )

        XCTAssertThrowsError(
            try lock.withLock {
                bodyCalls.update { $0 += 1 }
            }
        ) { error in
            XCTAssertTrue(error is JournalRepositoryLockOutcomeIndeterminate)
        }
        XCTAssertEqual(bodyCalls.value, 1)
        XCTAssertEqual(unlockCalls.value, 1)

        XCTAssertThrowsError(
            try lock.withLock {
                bodyCalls.update { $0 += 1 }
            }
        ) { error in
            guard case JournalRepositoryLockError.unavailableAfterIndeterminateRelease = error else {
                return XCTFail("Poisoned lock returned unexpected error: \(error)")
            }
        }
        XCTAssertEqual(bodyCalls.value, 1, "A poisoned lock must fail before entering another body.")
        XCTAssertEqual(unlockCalls.value, 1)
    }

    func testIndeterminateUnlockPreservesTypedBodyFailureThenPoisons() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer { try? FileManager.default.removeItem(at: support.deletingLastPathComponent()) }
        let bodyCalls = RepositoryLockTestBox(0)
        let lock = try JournalRepositoryLock(
            rootURL: root,
            recoveryRootURL: support,
            beforeUnlock: { throw RepositoryLockTestError.expected }
        )

        XCTAssertThrowsError(
            try lock.withLock {
                bodyCalls.update { $0 += 1 }
                throw RepositoryLockTestError.expected
            }
        ) { error in
            guard case RepositoryLockTestError.expected = error else {
                return XCTFail("Unlock failure erased the typed body error: \(error)")
            }
        }
        XCTAssertEqual(bodyCalls.value, 1)
        XCTAssertThrowsError(
            try lock.withLock {
                bodyCalls.update { $0 += 1 }
            }
        ) { error in
            guard case JournalRepositoryLockError.unavailableAfterIndeterminateRelease = error else {
                return XCTFail("Poisoned lock returned unexpected error: \(error)")
            }
        }
        XCTAssertEqual(bodyCalls.value, 1)
    }

    func testDurableAuthorityFenceAllowsOnlyLegacyConfirmedBeforeBody() throws {
        for targetState in JournalManagedAuthorityHighWaterState.allCasesForLockTest {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let support = try makeSupportRoot(for: root)
            defer {
                try? FileManager.default.removeItem(
                    at: support.deletingLastPathComponent()
                )
            }
            let rootID = JournalRootID(identityMaterial: root.path)
            let protectedMirror = RepositoryLockAuthorityMirror()
            let keychainMirror = RepositoryLockAuthorityMirror()
            let ledger = JournalManagedAuthorityHighWaterLedger(
                rootID: rootID,
                protectedStorageMirror: protectedMirror,
                keychainMirror: keychainMirror
            )
            _ = try ledger.confirmLegacyAuthority(
                JournalLegacyAuthorityVerification(
                    rootID: rootID,
                    writerRegistryGenerationDigest: String(
                        repeating: "a",
                        count: 64
                    ),
                    accountScopeDigest: String(repeating: "b", count: 64),
                    rootFingerprint: String(repeating: "c", count: 64),
                    minimumWriterBuild: 76,
                    writerProtocolVersion: .branchSnapshotV4
                )
            )
            if targetState >= .cutoverPreparing {
                _ = try ledger.advanceManagedAuthority(
                    to: .cutoverPreparing,
                    witnessDigest: String(repeating: "d", count: 64)
                )
            }
            if targetState == .managedCommitted {
                _ = try ledger.advanceManagedAuthority(
                    to: .managedCommitted,
                    witnessDigest: String(repeating: "d", count: 64)
                )
            }
            let guarded = try JournalRepositoryLock(
                rootURL: root,
                recoveryRootURL: support,
                authorityHighWaterLedger: ledger
            )
            var bodyCount = 0

            if targetState == .legacyFileConfirmed {
                XCTAssertNoThrow(
                    try guarded.withLock {
                        bodyCount += 1
                    }
                )
                XCTAssertEqual(bodyCount, 1)
            } else {
                XCTAssertThrowsError(
                    try guarded.withLock {
                        bodyCount += 1
                    }
                ) { error in
                    guard case JournalRepositoryLockError
                        .legacyAuthorityUnavailable = error else {
                        return XCTFail("Unexpected durable fence error: \(error)")
                    }
                }
                XCTAssertEqual(
                    bodyCount,
                    0,
                    "Durable managed high-water must reject before the legacy body."
                )
            }
        }
    }

    func testManagedAuthorityFileLockRevalidatesAnchorAfterFlockBeforeBody()
        async throws
    {
        #if os(macOS)
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let support = try makeSupportRoot(for: root)
        defer {
            try? FileManager.default.removeItem(
                at: support.deletingLastPathComponent()
            )
        }
        let fileSystem = try POSIXJournalFileSystem(rootURL: support)
        let lockURL = support.appendingPathComponent(
            "managed-authority-high-water-anchor-test.lock",
            isDirectory: false
        )
        let prelockValidated = DispatchSemaphore(value: 0)
        let lock = try JournalManagedAuthorityFileLock(
            lockFileURL: lockURL,
            fileSystem: fileSystem,
            afterPrelockValidation: {
                prelockValidated.signal()
            }
        )
        let holderAcquiredURL = support.appendingPathComponent(
            "holder-acquired",
            isDirectory: false
        )
        let releaseHolderURL = support.appendingPathComponent(
            "release-holder",
            isDirectory: false
        )
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            descriptor = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            with open(sys.argv[2], "wb") as marker:
                marker.write(b"held")
                marker.flush()
                os.fsync(marker.fileno())
            while not os.path.exists(sys.argv[3]):
                time.sleep(0.005)
            fcntl.flock(descriptor, fcntl.LOCK_UN)
            os.close(descriptor)
            """,
            lockURL.path,
            holderAcquiredURL.path,
            releaseHolderURL.path,
        ]
        defer {
            if holder.isRunning {
                holder.terminate()
                holder.waitUntilExit()
            }
        }
        try holder.run()
        XCTAssertTrue(
            waitForFile(at: holderAcquiredURL, timeout: 2),
            "Subprocess did not acquire the original lock inode."
        )

        let bodyCalls = RepositoryLockTestBox(0)
        let outcome = Task.detached(priority: .userInitiated) {
            Result {
                try lock.withLock {
                    bodyCalls.update { $0 += 1 }
                }
            }
        }
        XCTAssertEqual(
            prelockValidated.wait(timeout: .now() + 2),
            .success,
            "Contender did not finish its pre-flock anchor validation."
        )
        try FileManager.default.removeItem(at: lockURL)
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: lockURL.path,
                contents: Data([1])
            )
        )
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: releaseHolderURL.path,
                contents: Data([1])
            )
        )

        let result = await outcome.value
        XCTAssertThrowsError(try result.get()) { error in
            guard case JournalManagedAuthorityError.unsafeMirror = error else {
                return XCTFail("Unexpected replaced-anchor error: \(error)")
            }
        }
        XCTAssertEqual(
            bodyCalls.value,
            0,
            "A replaced lock path must fail closed before the protected body."
        )
        XCTAssertTrue(waitForProcessExit(holder, timeout: 2))
        #endif
    }
}

private extension JournalManagedAuthorityHighWaterState {
    static var allCasesForLockTest: [Self] {
        [.legacyFileConfirmed, .cutoverPreparing, .managedCommitted]
    }
}

private final class RepositoryLockAuthorityMirror:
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
