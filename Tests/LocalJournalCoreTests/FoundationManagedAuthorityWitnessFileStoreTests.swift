import Darwin
import Dispatch
import Foundation
import XCTest
@testable import LocalJournalCore
@testable import LocalJournalCoreInternalSupport

final class FoundationManagedAuthorityWitnessFileStoreTests: XCTestCase {
    func testCanonicalBoundedWitnessSurvivesRestartAtExactSupportLocation() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "restart")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let store = try fixture.store()

        try store.persist(witness)

        let bytes = try Data(contentsOf: store.witnessURL)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(bytes, try encoder.encode(witness))
        XCTAssertLessThanOrEqual(bytes.count, 128 * 1_024)
        XCTAssertEqual(
            store.witnessURL,
            fixture.supportLocation.recoveryRootURL.appendingPathComponent(
                "managed-authority-witness-v1.json",
                isDirectory: false
            )
        )
        XCTAssertEqual(try fixture.store().load(), witness)
    }

    func testPersistRejectsUnboundedNonASCIIAndMalformedFieldsBeforeWriting() throws {
        enum InvalidField: CaseIterable {
            case nonASCIILocalStoreID
            case overlongLocalStoreID
            case uppercaseFixtureRunAuthorityDigest
            case shortDatabaseIdentityDigest
        }

        let validBoundary = try ManagedAuthorityWitnessFileFixture(
            label: "field-valid-boundary"
        )
        defer { validBoundary.remove() }
        let boundaryWitness = try validBoundary.witness(
            salt: "a",
            localStoreID: String(repeating: "x", count: 256)
        )
        try validBoundary.store().persist(boundaryWitness)
        XCTAssertEqual(try validBoundary.store().load(), boundaryWitness)

        for invalidField in InvalidField.allCases {
            let fixture = try ManagedAuthorityWitnessFileFixture(
                label: "field-\(invalidField)"
            )
            defer { fixture.remove() }
            let witness: JournalManagedAuthorityWitness
            switch invalidField {
            case .nonASCIILocalStoreID:
                witness = try fixture.witness(
                    salt: "a",
                    localStoreID: "fixture-\u{00e9}"
                )
            case .overlongLocalStoreID:
                witness = try fixture.witness(
                    salt: "a",
                    localStoreID: String(repeating: "x", count: 257)
                )
            case .uppercaseFixtureRunAuthorityDigest:
                witness = try fixture.witness(
                    salt: "a",
                    fixtureRunAuthorityDigest: String(
                        repeating: "A",
                        count: 64
                    )
                )
            case .shortDatabaseIdentityDigest:
                witness = try fixture.witness(
                    salt: "a",
                    databaseIdentityDigest: String(
                        repeating: "b",
                        count: 63
                    )
                )
            }
            let store = try fixture.store()

            XCTAssertThrowsError(try store.persist(witness))
            XCTAssertNil(try store.load())
        }
    }

    func testLoadRejectsPathReplacementAfterReadingBeforeReturn() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(
            label: "replace-after-read"
        )
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let initialStore = try fixture.store()
        try initialStore.persist(witness)
        let destination = initialStore.witnessURL
        let originalIdentity = try fileIdentity(at: destination)
        let canonicalBytes = try canonicalManagedWitnessBytes(witness)
        let replacementObserved = ManagedWitnessLockedFlag()
        let checkingStore = try fixture.store(interruption: { checkpoint in
            guard checkpoint
                    == .afterWitnessBytesReadBeforeFinalIdentityValidation else {
                return
            }
            try FileManager.default.removeItem(at: destination)
            try canonicalBytes.write(
                to: destination,
                options: .withoutOverwriting
            )
            replacementObserved.setTrue()
        })

        XCTAssertThrowsError(try checkingStore.load())
        XCTAssertTrue(replacementObserved.value)
        XCTAssertNotEqual(try fileIdentity(at: destination), originalIdentity)
    }

    func testStoreDerivesExactRootBindingFromSupportLocation() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "root-a")
        defer { fixture.remove() }
        let other = try ManagedAuthorityWitnessFileFixture(label: "root-b")
        defer { other.remove() }
        let firstWitness = try fixture.witness(salt: "a")
        let otherWitness = try other.witness(salt: "b")

        try fixture.store().persist(firstWitness)
        XCTAssertNil(try other.store().load())
        XCTAssertThrowsError(try other.store().persist(firstWitness))
        XCTAssertThrowsError(try fixture.store().persist(otherWitness))
        XCTAssertEqual(try fixture.store().load(), firstWitness)
        XCTAssertNil(try other.store().load())
    }

    func testSameWitnessIsIdempotentWithoutReplacingInodeAndRebindingIsRejected() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "idempotent")
        defer { fixture.remove() }
        let first = try fixture.witness(salt: "a")
        let different = try fixture.witness(salt: "b")
        let store = try fixture.store()

        try store.persist(first)
        let before = try fileIdentity(at: store.witnessURL)
        try store.persist(first)
        let after = try fileIdentity(at: store.witnessURL)

        XCTAssertEqual(before, after)
        XCTAssertThrowsError(try store.persist(different))
        XCTAssertEqual(try store.load(), first)
    }

    func testRetryAfterRenameFailureSynchronizesDirectoryAndReadsBackBeforeSuccess() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "retry-sync")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")

        XCTAssertThrowsError(
            try fixture.store(
                failingAt: .afterRenameBeforeDirectorySync
            ).persist(witness)
        )

        let retry = try fixture.store(
            failingAt: .afterDirectorySynchronizedBeforeReadBack
        )
        XCTAssertThrowsError(try retry.persist(witness))

        let healthy = try fixture.store()
        try healthy.persist(witness)
        XCTAssertEqual(try healthy.load(), witness)
    }

    func testExclusiveInstallPreservesDifferentWitnessCreatedBeforeRename() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "exclusive-different")
        defer { fixture.remove() }
        let proposed = try fixture.witness(salt: "a")
        let competing = try fixture.witness(salt: "b")
        let competingBytes = try canonicalManagedWitnessBytes(competing)
        let destination = fixture.supportLocation.recoveryRootURL
            .appendingPathComponent(
                "managed-authority-witness-v1.json",
                isDirectory: false
            )
        let store = try fixture.store(interruption: { checkpoint in
            guard checkpoint == .afterTemporaryFileSynchronized else { return }
            try competingBytes.write(to: destination, options: .withoutOverwriting)
        })

        XCTAssertThrowsError(try store.persist(proposed))
        XCTAssertEqual(try Data(contentsOf: destination), competingBytes)
        XCTAssertEqual(try fixture.store().load(), competing)
    }

    func testExclusiveInstallReconcilesSameWitnessWithoutReplacingItsInode() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "exclusive-same")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let witnessBytes = try canonicalManagedWitnessBytes(witness)
        let destination = fixture.supportLocation.recoveryRootURL
            .appendingPathComponent(
                "managed-authority-witness-v1.json",
                isDirectory: false
            )
        let injectedIdentity = ManagedWitnessIdentityBox()
        let store = try fixture.store(interruption: { checkpoint in
            guard checkpoint == .afterTemporaryFileSynchronized else { return }
            try witnessBytes.write(to: destination, options: .withoutOverwriting)
            injectedIdentity.set(try fileIdentity(at: destination))
        })

        try store.persist(witness)

        XCTAssertEqual(
            try fileIdentity(at: destination),
            try XCTUnwrap(injectedIdentity.value)
        )
        XCTAssertEqual(try store.load(), witness)
    }

    func testReplacingLockInodeCannotCreateASecondConcurrentLockDomain() async throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "lock-replace")
        defer { fixture.remove() }
        let firstWitness = try fixture.witness(salt: "a")
        let secondWitness = try fixture.witness(salt: "b")
        let reachedReplacement = DispatchSemaphore(value: 0)
        let releaseFirstWriter = DispatchSemaphore(value: 0)
        let lockURL = fixture.supportLocation.recoveryRootURL
            .appendingPathComponent(
                "managed-authority-witness-v1.lock",
                isDirectory: false
            )
        let firstStore = try fixture.store(interruption: { checkpoint in
            guard checkpoint == .afterTemporaryFileSynchronized else { return }
            try FileManager.default.removeItem(at: lockURL)
            try Data([0]).write(to: lockURL, options: .withoutOverwriting)
            reachedReplacement.signal()
            releaseFirstWriter.wait()
        })
        let first = Task.detached {
            do {
                try firstStore.persist(firstWitness)
                return true
            } catch {
                return false
            }
        }
        XCTAssertEqual(reachedReplacement.wait(timeout: .now() + 2), .success)
        defer { releaseFirstWriter.signal() }

        let secondStore = try fixture.store()
        let secondCompleted = ManagedWitnessLockedFlag()
        let second = Task.detached {
            defer { secondCompleted.setTrue() }
            do {
                try secondStore.persist(secondWitness)
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        let secondWasBlocked = !secondCompleted.value
        releaseFirstWriter.signal()
        _ = await first.value
        _ = await second.value

        XCTAssertTrue(secondWasBlocked)
    }

    func testSubprocessCompetingInitialBindingUsesSameStableRootLock() async throws {
        #if os(macOS)
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "process-race")
        defer { fixture.remove() }
        let store = try fixture.store()
        let proposed = try fixture.witness(salt: "a")
        let competing = try fixture.witness(salt: "b")
        let root = fixture.supportLocation.recoveryRootURL
        let marker = fixture.container.appendingPathComponent("child-locked-root")
        let release = fixture.container.appendingPathComponent("release-child-root")
        let status = fixture.container.appendingPathComponent("child-install-status")
        let temporary = root.appendingPathComponent(
            ".managed-authority-witness-v1.tmp.\(UUID().uuidString.lowercased())"
        )
        let destination = store.witnessURL
        let competingBytesURL = fixture.container.appendingPathComponent(
            "competing-witness.json"
        )
        try canonicalManagedWitnessBytes(competing).write(
            to: competingBytesURL,
            options: .withoutOverwriting
        )
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            root, source, temporary, destination, marker, release, status = sys.argv[1:]
            rootfd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            fcntl.flock(rootfd, fcntl.LOCK_EX)
            with open(source, "rb") as incoming:
                payload = incoming.read()
            descriptor = os.open(
                temporary,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
            )
            os.write(descriptor, payload)
            os.fsync(descriptor)
            os.close(descriptor)
            with open(marker, "wb") as item:
                item.write(b"locked")
                item.flush()
                os.fsync(item.fileno())
            while not os.path.exists(release):
                time.sleep(0.01)
            try:
                os.link(temporary, destination)
                os.unlink(temporary)
                os.fsync(rootfd)
                outcome = b"installed"
            except FileExistsError:
                outcome = b"exists"
            with open(status, "wb") as item:
                item.write(outcome)
                item.flush()
                os.fsync(item.fileno())
            fcntl.flock(rootfd, fcntl.LOCK_UN)
            os.close(rootfd)
            """,
            root.path,
            competingBytesURL.path,
            temporary.path,
            destination.path,
            marker.path,
            release.path,
            status.path,
        ]
        defer {
            if process.isRunning { process.terminate() }
        }
        try process.run()
        XCTAssertTrue(waitForManagedWitnessFile(at: marker, timeout: 2))

        let completed = ManagedWitnessLockedFlag()
        let parent = Task.detached {
            defer { completed.setTrue() }
            do {
                try store.persist(proposed)
                return true
            } catch {
                return false
            }
        }
        try await Task.sleep(for: .milliseconds(150))
        let parentWasBlocked = !completed.value
        try Data([1]).write(to: release, options: .withoutOverwriting)
        let parentSucceeded = await parent.value
        process.waitUntilExit()

        XCTAssertTrue(parentWasBlocked)
        XCTAssertFalse(parentSucceeded)
        XCTAssertEqual(try Data(contentsOf: status), Data("installed".utf8))
        XCTAssertEqual(try store.load(), competing)
        #endif
    }

    func testConcurrentStoresAllowOnlyOneExactInitialBinding() async throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "race")
        defer { fixture.remove() }
        let firstStore = try fixture.store()
        let secondStore = try fixture.store()
        let firstWitness = try fixture.witness(salt: "a")
        let secondWitness = try fixture.witness(salt: "b")

        async let firstSucceeded: Bool = Task.detached {
            do {
                try firstStore.persist(firstWitness)
                return true
            } catch {
                return false
            }
        }.value
        async let secondSucceeded: Bool = Task.detached {
            do {
                try secondStore.persist(secondWitness)
                return true
            } catch {
                return false
            }
        }.value
        let outcomes = await [firstSucceeded, secondSucceeded]

        XCTAssertEqual(outcomes.filter { $0 }.count, 1)
        let persisted = try firstStore.load()
        XCTAssertTrue(persisted == firstWitness || persisted == secondWitness)
    }

    func testCorruptNonCanonicalAndOversizedWitnessesFailClosed() throws {
        enum Damage {
            case corrupt
            case nonCanonical
            case oversized
        }

        for damage in [Damage.corrupt, .nonCanonical, .oversized] {
            let fixture = try ManagedAuthorityWitnessFileFixture(
                label: "damage-\(String(describing: damage))"
            )
            defer { fixture.remove() }
            let store = try fixture.store()
            let data: Data
            switch damage {
            case .corrupt:
                data = Data("not-json".utf8)
            case .nonCanonical:
                let witness = try fixture.witness(salt: "a")
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                var validButNonCanonical = try encoder.encode(witness)
                validButNonCanonical.append(0x0a)
                data = validButNonCanonical
            case .oversized:
                data = Data(repeating: 0x20, count: 128 * 1_024 + 1)
            }
            try data.write(to: store.witnessURL)

            XCTAssertThrowsError(try store.load())
        }
    }

    func testSymlinkDirectoryFIFOAndHardLinkWitnessesFailClosed() throws {
        enum UnsafeItem {
            case symbolicLink
            case directory
            case fifo
            case hardLink
        }

        for unsafeItem in [
            UnsafeItem.symbolicLink,
            .directory,
            .fifo,
            .hardLink,
        ] {
            let fixture = try ManagedAuthorityWitnessFileFixture(
                label: "unsafe-\(String(describing: unsafeItem))"
            )
            defer { fixture.remove() }
            let store = try fixture.store()
            let target = fixture.supportLocation.recoveryRootURL
                .appendingPathComponent("unsafe-target")
            switch unsafeItem {
            case .symbolicLink:
                try Data([1]).write(to: target)
                try FileManager.default.createSymbolicLink(
                    at: store.witnessURL,
                    withDestinationURL: target
                )
            case .directory:
                try FileManager.default.createDirectory(
                    at: store.witnessURL,
                    withIntermediateDirectories: false
                )
            case .fifo:
                let result = store.witnessURL.path.withCString {
                    Darwin.mkfifo($0, S_IRUSR | S_IWUSR)
                }
                XCTAssertEqual(result, 0)
            case .hardLink:
                try Data([2]).write(to: target)
                try FileManager.default.linkItem(
                    at: target,
                    to: store.witnessURL
                )
            }

            XCTAssertThrowsError(try store.load())
        }
    }

    func testFaultAfterTemporarySyncLeavesDestinationMissing() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "fault-temp")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let store = try fixture.store(
            failingAt: .afterTemporaryFileSynchronized
        )

        XCTAssertThrowsError(try store.persist(witness))
        XCTAssertNil(try fixture.store().load())
    }

    func testFaultAfterRenameBeforeDirectorySyncRestartsWithExactWitness() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "fault-rename")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let store = try fixture.store(
            failingAt: .afterRenameBeforeDirectorySync
        )

        XCTAssertThrowsError(try store.persist(witness))
        let restarted = try fixture.store()
        XCTAssertEqual(try restarted.load(), witness)
        try restarted.persist(witness)
        XCTAssertEqual(try restarted.load(), witness)
    }

    func testFaultAfterDirectorySyncBeforeReadBackRestartsWithExactWitness() throws {
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "fault-readback")
        defer { fixture.remove() }
        let witness = try fixture.witness(salt: "a")
        let store = try fixture.store(
            failingAt: .afterDirectorySynchronizedBeforeReadBack
        )

        XCTAssertThrowsError(try store.persist(witness))
        let restarted = try fixture.store()
        XCTAssertEqual(try restarted.load(), witness)
        try restarted.persist(witness)
    }

    func testSubprocessFlockBlocksPersistUntilRelease() async throws {
        #if os(macOS)
        let fixture = try ManagedAuthorityWitnessFileFixture(label: "flock")
        defer { fixture.remove() }
        let store = try fixture.store()
        let attempted = fixture.container.appendingPathComponent("child-attempted")
        let release = fixture.container.appendingPathComponent("release-child")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [
            "-c",
            """
            import fcntl, os, sys, time
            descriptor = os.open(
                sys.argv[1],
                os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW,
            )
            fcntl.flock(descriptor, fcntl.LOCK_EX)
            with open(sys.argv[2], "wb") as marker:
                marker.write(b"locked")
                marker.flush()
                os.fsync(marker.fileno())
            while not os.path.exists(sys.argv[3]):
                time.sleep(0.01)
            fcntl.flock(descriptor, fcntl.LOCK_UN)
            os.close(descriptor)
            """,
            fixture.supportLocation.recoveryRootURL.path,
            attempted.path,
            release.path,
        ]
        defer {
            if process.isRunning { process.terminate() }
        }
        try process.run()
        XCTAssertTrue(waitForManagedWitnessFile(at: attempted, timeout: 2))

        let completed = ManagedWitnessLockedFlag()
        let witness = try fixture.witness(salt: "a")
        let persist = Task.detached {
            try store.persist(witness)
            completed.setTrue()
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(completed.value)

        try Data([1]).write(to: release)
        try await persist.value
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertEqual(try store.load(), witness)
        #endif
    }
}

private struct ManagedAuthorityWitnessFileIdentity: Equatable {
    let device: UInt64
    let inode: UInt64
}

private func fileIdentity(
    at url: URL
) throws -> ManagedAuthorityWitnessFileIdentity {
    var information = stat()
    let result = url.path.withCString { Darwin.lstat($0, &information) }
    guard result == 0 else {
        throw CocoaError(.fileReadUnknown)
    }
    return ManagedAuthorityWitnessFileIdentity(
        device: UInt64(bitPattern: Int64(information.st_dev)),
        inode: UInt64(information.st_ino)
    )
}

private enum ManagedAuthorityWitnessInjectedFailure: Error {
    case stop
}

private final class ManagedAuthorityWitnessFileFixture {
    let container: URL
    let supportLocation: JournalRepositorySupportLocation
    let rootID: JournalRootID

    init(label: String) throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalManagedWitness-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        let repositoriesRoot = container.appendingPathComponent(
            "support",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: repositoriesRoot,
            withIntermediateDirectories: true
        )
        rootID = JournalRootID(
            identityMaterial: "managed-witness-\(label)-\(UUID().uuidString)"
        )
        supportLocation = try JournalRepositorySupportLocation(
            rootID: rootID,
            repositoriesRootURL: repositoriesRoot
        )
    }

    func store(
        failingAt checkpoint:
            JournalManagedAuthorityWitnessStoreCheckpoint? = nil,
        interruption:
            @escaping @Sendable (
                JournalManagedAuthorityWitnessStoreCheckpoint
            ) throws -> Void = { _ in }
    ) throws -> FileJournalManagedAuthorityWitnessStore {
        try FileJournalManagedAuthorityWitnessStore(
            supportLocation: supportLocation,
            interruption: { observed in
                if observed == checkpoint {
                    throw ManagedAuthorityWitnessInjectedFailure.stop
                }
                try interruption(observed)
            }
        )
    }

    func witness(
        salt: Character,
        localStoreID: String? = nil,
        fixtureRunAuthorityDigest: String? = nil,
        databaseIdentityDigest: String? = nil
    ) throws -> JournalManagedAuthorityWitness {
        let digest = String(repeating: String(salt), count: 64)
        let alternate = salt == "a" ? "b" : "a"
        let alternateDigest = String(repeating: alternate, count: 64)
        let evidence = JournalManagedAuthorityCutoverPreflightEvidence(
            ownership: .taskOwnedFixture,
            runID: UUID(),
            runRootURL: container,
            legacyRootURL: container.appendingPathComponent("legacy"),
            databaseURL: container.appendingPathComponent("journal.sqlite"),
            rootID: rootID,
            namespaceID: digest,
            localStoreID: localStoreID ?? "fixture-\(salt)",
            migrationEpochDigest: alternateDigest,
            manifestDigest: digest,
            lineageDigest: alternateDigest,
            parityDigest: digest,
            backupDigest: alternateDigest,
            writerLockDigest: digest,
            writerLockHeld: true,
            unresolvedWorkCount: 0,
            requiredFreeBytes: 1,
            availableFreeBytes: 2,
            cloudEventPublishEnabled: false,
            cloudEventFetchEnabled: false
        )
        return try JournalManagedAuthorityWitness.issue(
            binding: JournalManagedAuthorityCutoverBinding(
                evidence,
                fixtureRunAuthorityDigest:
                    fixtureRunAuthorityDigest ?? digest,
                databaseIdentityDigest:
                    databaseIdentityDigest ?? alternateDigest
            )
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }
}

private final class ManagedWitnessIdentityBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: ManagedAuthorityWitnessFileIdentity?

    var value: ManagedAuthorityWitnessFileIdentity? {
        lock.withLock { storage }
    }

    func set(_ value: ManagedAuthorityWitnessFileIdentity) {
        lock.withLock { storage = value }
    }
}

private func canonicalManagedWitnessBytes(
    _ witness: JournalManagedAuthorityWitness
) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(witness)
}

private final class ManagedWitnessLockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool { lock.withLock { storage } }
    func setTrue() { lock.withLock { storage = true } }
}

private func waitForManagedWitnessFile(
    at url: URL,
    timeout: TimeInterval
) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return FileManager.default.fileExists(atPath: url.path)
}
