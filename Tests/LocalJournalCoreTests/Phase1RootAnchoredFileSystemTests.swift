import Darwin
import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase1RootAnchoredFileSystemTests: XCTestCase {
    func testUbiquityContainerLookupIsReusedBrieflyAndNeverCachedWhenMissing() {
        final class Clock: @unchecked Sendable {
            var nanoseconds: UInt64 = 1_000
        }
        let clock = Clock()
        let cache = JournalUbiquityContainerURLCache(
            lifetimeNanoseconds: 2_000,
            now: { clock.nanoseconds }
        )
        let container = URL(fileURLWithPath: "/container", isDirectory: true)
        var lookups = 0

        XCTAssertNil(cache.url { lookups += 1; return nil })
        XCTAssertNil(cache.url { lookups += 1; return nil })
        XCTAssertEqual(lookups, 2, "A missing container must be asked again every time.")

        XCTAssertEqual(cache.url { lookups += 1; return container }, container)
        clock.nanoseconds += 1_999
        XCTAssertEqual(cache.url { lookups += 1; return container }, container)
        XCTAssertEqual(lookups, 3, "One resolution serves a burst of validations.")

        clock.nanoseconds += 1
        XCTAssertNil(cache.url { lookups += 1; return nil })
        XCTAssertEqual(lookups, 4, "An expired URL is resolved again and may fail closed.")
        XCTAssertNil(cache.url { lookups += 1; return nil })
        XCTAssertEqual(lookups, 5)
    }

    func testRepeatedRootEnumerationUsesIndependentDirectoryOffsets() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("journal", isDirectory: true)
        try createDirectory(root)
        try Data("one".utf8).write(to: root.appendingPathComponent("one.md"))
        try Data("two".utf8).write(to: root.appendingPathComponent("two.md"))
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)

        let expected = Set(["one.md", "two.md"])
        for _ in 0..<3 {
            XCTAssertEqual(
                Set(try fileSystem.contentsOfDirectory(at: root).map(\.lastPathComponent)),
                expected
            )
        }
    }

    func testMissingRootIsObservedButNeverCreated() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let missingRoot = container.appendingPathComponent("missing-journal", isDirectory: true)

        XCTAssertThrowsError(try POSIXJournalFileSystem(rootURL: missingRoot)) { error in
            guard case JournalFileSystemError.rootUnavailable = error else {
                return XCTFail("Expected rootUnavailable, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingRoot.path))

        let lazy = POSIXJournalFileSystem()
        XCTAssertEqual(try lazy.itemType(at: missingRoot), .missing)
        XCTAssertThrowsError(try lazy.createDirectory(at: missingRoot)) { error in
            guard case JournalFileSystemError.rootUnavailable = error else {
                return XCTFail("Expected rootUnavailable, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try lazy.writeNewRegularFile(
                Data("ghost".utf8),
                to: missingRoot.appendingPathComponent("ghost.md")
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: missingRoot.path),
            "A missing production root must not create ghost infrastructure"
        )
    }

    func testCustomAncestorAndDescendantSymlinksAndHardLinksFailClosed() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let realParent = container.appendingPathComponent("real-parent", isDirectory: true)
        let root = realParent.appendingPathComponent("journal", isDirectory: true)
        let outside = container.appendingPathComponent("outside", isDirectory: true)
        try createDirectory(root)
        try createDirectory(outside)
        let outsideFile = outside.appendingPathComponent("sentinel.md")
        try Data("sentinel".utf8).write(to: outsideFile)

        let aliasParent = container.appendingPathComponent("alias-parent", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: aliasParent,
            withDestinationURL: realParent
        )
        let aliasedRoot = aliasParent.appendingPathComponent("journal", isDirectory: true)
        XCTAssertThrowsError(try POSIXJournalFileSystem(rootURL: aliasedRoot)) { error in
            guard case JournalFileSystemError.unsafeAncestor(_, .symbolicLink) = error else {
                return XCTFail("Expected ancestor-symlink rejection, got \(error)")
            }
        }

        let fileSystem = try POSIXJournalFileSystem(rootURL: root)
        let descendantAlias = root.appendingPathComponent("outside-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(
            at: descendantAlias,
            withDestinationURL: outside
        )
        let escapedRead = descendantAlias.appendingPathComponent("sentinel.md")
        XCTAssertThrowsError(try fileSystem.readRegularFile(at: escapedRead)) { error in
            guard case JournalFileSystemError.unsafeAncestor(_, .symbolicLink) = error else {
                return XCTFail("Expected descendant-symlink rejection, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try fileSystem.writeNewRegularFile(
                Data("attack".utf8),
                to: descendantAlias.appendingPathComponent("attack.md")
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: outside.appendingPathComponent("attack.md").path
            )
        )
        XCTAssertThrowsError(try fileSystem.itemType(at: outsideFile)) { error in
            guard case JournalFileSystemError.pathEscapesRoot = error else {
                return XCTFail("Expected lexical root escape rejection, got \(error)")
            }
        }

        let hardLink = root.appendingPathComponent("hard-linked-sentinel.md")
        try FileManager.default.linkItem(at: outsideFile, to: hardLink)
        XCTAssertEqual(try fileSystem.itemType(at: hardLink), .regularFile)
        XCTAssertThrowsError(try fileSystem.readRegularFile(at: hardLink)) { error in
            guard case JournalFileSystemError.unsafeLinkCount = error else {
                return XCTFail("Expected hard-link rejection, got \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "sentinel")
    }

    func testRootDeleteRecreateAndSubstitutionAreRejectedByIdentity() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }

        let substitutedRoot = container.appendingPathComponent("substituted", isDirectory: true)
        try createDirectory(substitutedRoot)
        let substitutionFileSystem = try POSIXJournalFileSystem(rootURL: substitutedRoot)
        let originalIdentity = try XCTUnwrap(substitutionFileSystem.rootIdentity)
        let retainedRoot = container.appendingPathComponent("substituted-original", isDirectory: true)
        try FileManager.default.moveItem(at: substitutedRoot, to: retainedRoot)
        try createDirectory(substitutedRoot)

        XCTAssertThrowsError(
            try substitutionFileSystem.writeNewRegularFile(
                Data("must not install".utf8),
                to: substitutedRoot.appendingPathComponent("entry.md")
            )
        ) { error in
            guard case JournalFileSystemError.rootIdentityChanged = error else {
                return XCTFail("Expected substituted-root rejection, got \(error)")
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: substitutedRoot.appendingPathComponent("entry.md").path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: retainedRoot.appendingPathComponent("entry.md").path
            )
        )

        let recreatedRoot = container.appendingPathComponent("recreated", isDirectory: true)
        try createDirectory(recreatedRoot)
        let recreationFileSystem = try POSIXJournalFileSystem(rootURL: recreatedRoot)
        let beforeRecreation = try XCTUnwrap(recreationFileSystem.rootIdentity)
        try FileManager.default.removeItem(at: recreatedRoot)
        try createDirectory(recreatedRoot)
        let newFileSystem = try POSIXJournalFileSystem(rootURL: recreatedRoot)
        let afterRecreation = try XCTUnwrap(newFileSystem.rootIdentity)
        XCTAssertNotEqual(beforeRecreation, afterRecreation)
        XCTAssertNotEqual(originalIdentity, afterRecreation)
        XCTAssertThrowsError(try recreationFileSystem.itemType(at: recreatedRoot)) { error in
            guard case JournalFileSystemError.rootIdentityChanged = error else {
                return XCTFail("Expected delete/recreate rejection, got \(error)")
            }
        }
    }

    func testParentSymlinkSwapAfterValidationCannotRedirectWrite() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let trustedParent = container.appendingPathComponent("trusted-parent", isDirectory: true)
        let root = trustedParent.appendingPathComponent("journal", isDirectory: true)
        let retainedParent = container.appendingPathComponent("trusted-parent-retained", isDirectory: true)
        let attackerParent = container.appendingPathComponent("attacker-parent", isDirectory: true)
        let attackerRoot = attackerParent.appendingPathComponent("journal", isDirectory: true)
        try createDirectory(root)
        try createDirectory(attackerRoot)

        let swap = FileSystemTestHook { _ in
            try FileManager.default.moveItem(at: trustedParent, to: retainedParent)
            try FileManager.default.createSymbolicLink(
                at: trustedParent,
                withDestinationURL: attackerParent
            )
        }
        let recorder = DurabilityRecorder()
        let fileSystem = try POSIXJournalFileSystem(
            testingRootURL: root,
            durabilityObserver: recorder.record,
            beforeDurableSync: swap.run
        )
        let destination = root.appendingPathComponent("entry.md")

        XCTAssertThrowsError(
            try fileSystem.writeNewRegularFile(Data("trusted bytes".utf8), to: destination)
        ) { error in
            guard case JournalFileSystemError.unsafeAncestor(_, .symbolicLink) = error else {
                return XCTFail("Expected post-operation parent-swap rejection, got \(error)")
            }
        }
        XCTAssertNil(swap.error)
        XCTAssertEqual(recorder.events.count, 1)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: attackerRoot.appendingPathComponent("entry.md").path
            ),
            "Descriptor-relative write must never follow the substituted parent"
        )
        XCTAssertEqual(
            try String(
                contentsOf: retainedParent
                    .appendingPathComponent("journal/entry.md"),
                encoding: .utf8
            ),
            "trusted bytes",
            "A race may leave a safe write in the original anchored root, never the substitute"
        )
    }

    func testNewFileSyncUsesOpenedDescriptorAndDetectsPathReplacement() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("journal", isDirectory: true)
        try createDirectory(root)
        let target = root.appendingPathComponent("entry.md")
        let movedOriginal = root.appendingPathComponent("entry-original.md")
        let replacementBytes = Data("replacement namespace bytes".utf8)

        let replacement = FileSystemTestHook { url in
            try FileManager.default.moveItem(at: url, to: movedOriginal)
            try replacementBytes.write(to: url)
        }
        let recorder = DurabilityRecorder()
        let fileSystem = try POSIXJournalFileSystem(
            testingRootURL: root,
            durabilityObserver: recorder.record,
            beforeDurableSync: replacement.run
        )

        XCTAssertThrowsError(
            try fileSystem.writeNewRegularFile(Data("original durable bytes".utf8), to: target)
        ) { error in
            guard case JournalFileSystemError.rootIdentityChanged = error else {
                return XCTFail("Expected write-path identity rejection, got \(error)")
            }
        }
        XCTAssertNil(replacement.error)
        let event = try XCTUnwrap(recorder.events.last)
        XCTAssertEqual(event, fileSystem.lastDurabilityEvent)
        XCTAssertEqual(event.inode, try inode(at: movedOriginal))
        XCTAssertNotEqual(event.inode, try inode(at: target))
        XCTAssertEqual(
            try String(contentsOf: movedOriginal, encoding: .utf8),
            "original durable bytes"
        )
        XCTAssertEqual(try Data(contentsOf: target), replacementBytes)
    }

    func testDescendantParentSwapAfterOpenIsDetectedWithoutRedirectingWrite() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("journal", isDirectory: true)
        let entries = root.appendingPathComponent("entries", isDirectory: true)
        let retainedEntries = root.appendingPathComponent("entries-retained", isDirectory: true)
        try createDirectory(entries)

        let swap = FileSystemTestHook { _ in
            try FileManager.default.moveItem(at: entries, to: retainedEntries)
            try FileManager.default.createDirectory(
                at: entries,
                withIntermediateDirectories: false
            )
        }
        let fileSystem = try POSIXJournalFileSystem(
            testingRootURL: root,
            beforeDurableSync: swap.run
        )
        let destination = entries.appendingPathComponent("entry.md")

        XCTAssertThrowsError(
            try fileSystem.writeNewRegularFile(Data("anchored bytes".utf8), to: destination)
        ) { error in
            guard case JournalFileSystemError.rootIdentityChanged = error else {
                return XCTFail("Expected descendant-parent identity rejection, got \(error)")
            }
        }
        XCTAssertNil(swap.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(
            try String(
                contentsOf: retainedEntries.appendingPathComponent("entry.md"),
                encoding: .utf8
            ),
            "anchored bytes"
        )
    }

    func testUnsupportedFullSyncFallbackIsExplicitAndAuditable() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("journal", isDirectory: true)
        try createDirectory(root)
        let recorder = DurabilityRecorder()
        let fileSystem = try POSIXJournalFileSystem(
            testingRootURL: root,
            durabilityObserver: recorder.record,
            fullSyncAttempt: { _ in ENOTSUP }
        )
        let destination = root.appendingPathComponent("entry.md")

        try fileSystem.writeNewRegularFile(Data("fallback durable".utf8), to: destination)

        let event = try XCTUnwrap(recorder.events.last)
        XCTAssertEqual(event.method, .fsyncFallback(fullFSyncError: ENOTSUP))
        XCTAssertEqual(event, fileSystem.lastDurabilityEvent)
        XCTAssertEqual(event.volumeDevice, try device(at: destination))
        XCTAssertEqual(event.inode, try inode(at: destination))
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "fallback durable")
    }

    func testBoundedReadAcceptsExactLimitAndRejectsOversizedAndSparseFiles() throws {
        let container = try makeContainer()
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("journal", isDirectory: true)
        try createDirectory(root)
        let fileSystem = try POSIXJournalFileSystem(rootURL: root)

        let exact = root.appendingPathComponent("exact.bin")
        try Data(repeating: 0x5a, count: 4_096).write(to: exact)
        XCTAssertEqual(
            try fileSystem.readRegularFile(at: exact, maximumBytes: 4_096),
            Data(repeating: 0x5a, count: 4_096)
        )

        let oversized = root.appendingPathComponent("oversized.bin")
        try Data(repeating: 0x41, count: 4_097).write(to: oversized)
        XCTAssertThrowsError(
            try fileSystem.readRegularFile(at: oversized, maximumBytes: 4_096)
        ) { error in
            guard case let JournalFileSystemError.posix(operation, _, code) = error else {
                return XCTFail("Expected bounded-read rejection, got \(error)")
            }
            XCTAssertEqual(operation, "bounded read")
            XCTAssertEqual(code, EFBIG)
        }

        let sparse = root.appendingPathComponent("sparse.bin")
        let descriptor = sparse.path.withCString {
            Darwin.open($0, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        }
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { if descriptor >= 0 { _ = Darwin.close(descriptor) } }
        XCTAssertEqual(Darwin.ftruncate(descriptor, 64 * 1024 * 1024), 0)
        XCTAssertThrowsError(
            try fileSystem.readRegularFile(at: sparse, maximumBytes: 4_096)
        ) { error in
            guard case let JournalFileSystemError.posix(operation, _, code) = error else {
                return XCTFail("Expected sparse bounded-read rejection, got \(error)")
            }
            XCTAssertEqual(operation, "bounded read")
            XCTAssertEqual(code, EFBIG)
        }
    }

    private func makeContainer() throws -> URL {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournalRootFD-\(UUID().uuidString)", isDirectory: true)
        try createDirectory(container)
        return container
    }

    private func createDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
    }

    private func inode(at url: URL) throws -> UInt64 {
        let value = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber]
                as? NSNumber
        )
        return value.uint64Value
    }

    private func device(at url: URL) throws -> UInt64 {
        let value = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.systemNumber]
                as? NSNumber
        )
        return value.uint64Value
    }
}

private final class DurabilityRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [JournalFileDurabilityEvent] = []

    var events: [JournalFileDurabilityEvent] {
        lock.withLock { storage }
    }

    func record(_ event: JournalFileDurabilityEvent) {
        lock.withLock { storage.append(event) }
    }
}

private final class FileSystemTestHook: @unchecked Sendable {
    private let lock = NSLock()
    private let action: @Sendable (URL) throws -> Void
    private var didRun = false
    private var storedError: Error?

    init(action: @escaping @Sendable (URL) throws -> Void) {
        self.action = action
    }

    var error: Error? {
        lock.withLock { storedError }
    }

    func run(_ url: URL) {
        let shouldRun = lock.withLock { () -> Bool in
            guard !didRun else { return false }
            didRun = true
            return true
        }
        guard shouldRun else { return }
        do {
            try action(url)
        } catch {
            lock.withLock { storedError = error }
        }
    }
}
