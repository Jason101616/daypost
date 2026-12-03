import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1WriterCapabilityWitnessTests: XCTestCase {
    private let device = String(repeating: "a", count: 64)

    func testStaleStoreCannotOverwriteNewerWitness() throws {
        let fixture = try WitnessStoreFixture()
        defer { fixture.remove() }
        let first = try fixture.store()
        let staleInstance = try fixture.store()
        let old = witness(generation: 1, build: 100, registration: "1")
        let newer = witness(
            generation: 2,
            build: 101,
            registration: "2",
            seen: ["1", "2"]
        )

        try first.persist(old)
        try first.persist(newer)
        XCTAssertThrowsError(try staleInstance.persist(old)) { error in
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .rollbackDetected
            )
        }
        XCTAssertEqual(try staleInstance.load(), newer)
    }

    func testConcurrentStoresConvergeOnMonotonicHighWater() async throws {
        let fixture = try WitnessStoreFixture()
        defer { fixture.remove() }
        let first = try fixture.store()
        let second = try fixture.store()
        let old = witness(generation: 1, build: 100, registration: "1")
        let newer = witness(
            generation: 2,
            build: 101,
            registration: "2",
            seen: ["1", "2"]
        )
        try first.persist(old)

        async let newWrite: Void = Task.detached {
            try first.persist(newer)
        }.value
        async let staleWriteSucceeded: Bool = Task.detached {
            do {
                try second.persist(old)
                return true
            } catch {
                return false
            }
        }.value
        _ = try await newWrite
        _ = await staleWriteSucceeded

        XCTAssertEqual(try first.load(), newer)
    }

    func testSubprocessFlockBlocksWitnessPersistUntilRelease() async throws {
        #if os(macOS)
        let fixture = try WitnessStoreFixture()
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
            descriptor = os.open(sys.argv[1], os.O_RDWR | os.O_NOFOLLOW)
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
            store.lockFileURL.path,
            attempted.path,
            release.path,
        ]
        defer {
            if process.isRunning { process.terminate() }
        }
        try process.run()
        XCTAssertTrue(waitForFile(at: attempted, timeout: 2))

        let completed = LockedFlag()
        let initial = witness(generation: 1, build: 100, registration: "1")
        let persist = Task.detached {
            try store.persist(initial)
            completed.setTrue()
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertFalse(
            completed.value,
            "A separate process held the witness flock, but persist entered early."
        )

        try Data([1]).write(to: release)
        try await persist.value
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        XCTAssertNotNil(try store.load())
        #else
        // iOS/iPadOS cannot launch subprocesses. Preserve the cross-platform
        // test manifest with the closest supported invariant: independent
        // stores still converge on one monotonic witness under concurrency.
        let fixture = try WitnessStoreFixture()
        defer { fixture.remove() }
        let first = try fixture.store()
        let second = try fixture.store()
        let old = witness(generation: 1, build: 100, registration: "1")
        let newer = witness(
            generation: 2,
            build: 101,
            registration: "2",
            seen: ["1", "2"]
        )
        try first.persist(old)
        async let newWrite: Void = Task.detached {
            try first.persist(newer)
        }.value
        async let staleWriteSucceeded: Bool = Task.detached {
            do {
                try second.persist(old)
                return true
            } catch {
                return false
            }
        }.value
        _ = try await newWrite
        _ = await staleWriteSucceeded
        XCTAssertEqual(try first.load(), newer)
        #endif
    }

    func testLockPathReplacementAndSymlinkFailClosed() throws {
        do {
            let fixture = try WitnessStoreFixture()
            defer { fixture.remove() }
            let store = try fixture.store()
            try FileManager.default.removeItem(at: store.lockFileURL)
            try Data([9]).write(to: store.lockFileURL)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(
                    error as? JournalVersionedWriterRegistryError,
                    .unsafeOrMalformedRegistry
                )
            }
        }

        do {
            let fixture = try WitnessStoreFixture()
            defer { fixture.remove() }
            let store = try fixture.store()
            let target = fixture.container.appendingPathComponent("lock-target")
            try Data([7]).write(to: target)
            try FileManager.default.removeItem(at: store.lockFileURL)
            try FileManager.default.createSymbolicLink(
                at: store.lockFileURL,
                withDestinationURL: target
            )
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(
                    error as? JournalVersionedWriterRegistryError,
                    .unsafeOrMalformedRegistry
                )
            }
        }
    }

    func testLegacyWitnessIsNotSilentlyDiscarded() throws {
        let fixture = try WitnessStoreFixture()
        defer { fixture.remove() }
        let store = try fixture.store()
        let legacy = fixture.supportLocation.recoveryRootURL.appendingPathComponent(
            "writer-capability-witness-v1.json"
        )
        try Data("legacy-high-water".utf8).write(to: legacy)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(
                error as? JournalVersionedWriterRegistryError,
                .rollbackDetected
            )
        }
    }

    private func witness(
        generation: UInt64,
        build: Int,
        registration: Character,
        seen: [Character]? = nil
    ) -> JournalWriterCapabilityWitness {
        let current = String(repeating: String(registration), count: 64)
        let seenDigests = (seen ?? [registration]).map {
            String(repeating: String($0), count: 64)
        }
        return JournalWriterCapabilityWitness(
            lineageID: String(repeating: "b", count: 64),
            headEventHash: String(repeating: String(generation == 1 ? "c" : "d"), count: 64),
            generation: generation,
            minimumCompatibleBuild: build,
            minimumProtocolVersion: .revisionedPairV3,
            requiredDeviceIdentityDigests: [device],
            acknowledgementHighWater: [
                JournalWriterCapabilityWitnessAcknowledgement(
                    deviceIdentityDigest: device,
                    appBuild: build,
                    protocolVersion: .revisionedPairV3,
                    currentRegistrationDigest: current,
                    seenRegistrationDigests: seenDigests
                ),
            ],
            state: .active
        )
    }
}

private final class WitnessStoreFixture {
    let container: URL
    let supportLocation: JournalRepositorySupportLocation

    init() throws {
        container = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournalWitnessStore-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: container,
            withIntermediateDirectories: true
        )
        let supportRoot = container.appendingPathComponent(
            "support",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: supportRoot,
            withIntermediateDirectories: false
        )
        supportLocation = try JournalRepositorySupportLocation(
            rootID: JournalRootID(identityMaterial: UUID().uuidString),
            repositoriesRootURL: supportRoot
        )
    }

    func store() throws -> FileJournalWriterCapabilityWitnessStore {
        try FileJournalWriterCapabilityWitnessStore(
            supportLocation: supportLocation
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: container)
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = false

    var value: Bool { lock.withLock { storage } }
    func setTrue() { lock.withLock { storage = true } }
}

private func waitForFile(at url: URL, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        Thread.sleep(forTimeInterval: 0.01)
    }
    return FileManager.default.fileExists(atPath: url.path)
}
