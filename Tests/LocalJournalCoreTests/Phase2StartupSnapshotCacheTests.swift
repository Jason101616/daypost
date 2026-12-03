import XCTest
@testable import LocalJournalCore

final class Phase2StartupSnapshotCacheTests: XCTestCase {
    func testAutomaticBackupProjectionLoadsOnlyExactRootIdentity() async throws {
        let fixture = try makeAutomaticBackupFixture()
        defer { try? FileManager.default.removeItem(at: fixture.container) }
        let store = JournalStore(rootURL: fixture.journalRoot, deviceName: "startup-test")
        _ = try store.createEntry(
            on: DateFormatting.day(from: "2026-07-11")!,
            title: "Recovered immediately",
            body: "Visible without waiting for iCloud"
        )
        let rootID = try JournalRootID.descriptorAnchored(at: fixture.journalRoot)
        let destination = fixture.automaticBackupRoot
            .appendingPathComponent(rootID.opaqueValue, isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let service = try JournalBackupService.production(
            sourceRootURL: fixture.journalRoot,
            destinationRootURL: destination
        )
        _ = try await service.createBackup()

        let snapshot = try XCTUnwrap(
            JournalAutomaticBackupStartupProjection.load(
                automaticBackupRootURL: fixture.automaticBackupRoot,
                journalRootURL: fixture.journalRoot
            )
        )
        XCTAssertEqual(snapshot.active.count, 1)
        XCTAssertEqual(snapshot.active.first?.entry.title, "Recovered immediately")
        XCTAssertEqual(snapshot.active.first?.entry.body, "Visible without waiting for iCloud")

        let otherRoot = fixture.container.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        XCTAssertNil(try JournalAutomaticBackupStartupProjection.load(
            automaticBackupRootURL: fixture.automaticBackupRoot,
            journalRootURL: otherRoot
        ))
    }

    func testRetainedResolverDeliversLateResult() async {
        let startedAt = Date()
        let result: String? = await RetainedBackgroundResolver.value {
            Thread.sleep(forTimeInterval: 0.2)
            return "late iCloud root"
        }

        XCTAssertEqual(result, "late iCloud root")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(startedAt), 0.15)
    }

    func testRoundTripPreservesVersionedEntriesAndMedia() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = JournalStartupSnapshotCache(url: fixture.cacheURL)
        let first = try makeEntry(
            basename: "2026-07-11-first",
            title: "First cached entry",
            isTrashed: false,
            mediaKey: "cloud:first"
        )
        let second = try makeEntry(
            basename: "2026-07-11-second",
            title: "Second cached entry",
            isTrashed: true,
            mediaKey: "cloud:second"
        )
        let snapshot = JournalSnapshot(active: [first], trash: [second])

        try cache.save(
            snapshot: snapshot,
            containerIdentifier: "iCloud.example.journal",
            identityFingerprint: "account-a"
        )

        XCTAssertEqual(
            try cache.load(
                containerIdentifier: "iCloud.example.journal",
                identityFingerprint: "account-a"
            ),
            snapshot
        )
    }

    func testDifferentAccountOrContainerCannotReadSnapshot() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let cache = JournalStartupSnapshotCache(url: fixture.cacheURL)
        let snapshot = JournalSnapshot(
            active: [try makeEntry(
                basename: "2026-07-11-first",
                title: "Private cached entry",
                isTrashed: false,
                mediaKey: "cloud:private"
            )],
            trash: []
        )
        try cache.save(
            snapshot: snapshot,
            containerIdentifier: "iCloud.example.journal",
            identityFingerprint: "account-a"
        )

        XCTAssertNil(try cache.load(
            containerIdentifier: "iCloud.example.journal",
            identityFingerprint: "account-b"
        ))
        XCTAssertNil(try cache.load(
            containerIdentifier: "iCloud.other.journal",
            identityFingerprint: "account-a"
        ))
    }

    func testIdentityBindingNeverCarriesStateIntoAnotherAccount() {
        typealias Binding = JournalICloudIdentityBinding
        // Launch paints the signed-in account, or the last verified one while
        // the token is unavailable, never across a definite switch.
        XCTAssertEqual(Binding.startupIdentity(current: "a", lastVerified: "a"), "a")
        XCTAssertEqual(Binding.startupIdentity(current: nil, lastVerified: "a"), "a")
        XCTAssertEqual(Binding.startupIdentity(current: "b", lastVerified: nil), "b")
        XCTAssertNil(Binding.startupIdentity(current: "b", lastVerified: "a"))
        XCTAssertNil(Binding.startupIdentity(current: nil, lastVerified: nil))

        // A projection painted while signed out as A must not be kept,
        // saved or published once B attaches; unknown is not a match.
        XCTAssertTrue(Binding.stateMayFollow(bound: "a", current: "a"))
        XCTAssertFalse(Binding.stateMayFollow(bound: "a", current: "b"))
        XCTAssertFalse(Binding.stateMayFollow(bound: "a", current: nil))
        XCTAssertFalse(Binding.stateMayFollow(bound: nil, current: "b"))

        // Signing out alone is not a switch; the later sign-in is.
        XCTAssertFalse(Binding.hasDefinitelyChanged(bound: "a", current: "a"))
        XCTAssertFalse(Binding.hasDefinitelyChanged(bound: "a", current: nil))
        XCTAssertTrue(Binding.hasDefinitelyChanged(bound: "a", current: "b"))
        XCTAssertTrue(Binding.hasDefinitelyChanged(bound: nil, current: "b"))

        let ownerA = Binding.searchCacheOwner(
            isICloudContainerRoot: true,
            rootPath: "/container/Documents/LocalJournal",
            identityFingerprint: "a"
        )
        let ownerB = Binding.searchCacheOwner(
            isICloudContainerRoot: true,
            rootPath: "/container/Documents/LocalJournal",
            identityFingerprint: "b"
        )
        let folder = Binding.searchCacheOwner(
            isICloudContainerRoot: false,
            rootPath: "/container/Documents/LocalJournal",
            identityFingerprint: "a"
        )
        XCTAssertNotEqual(ownerA, ownerB)
        XCTAssertNotEqual(ownerA, folder)
    }

    private func makeFixture() throws -> (root: URL, cacheURL: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournal-StartupSnapshotCache-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return (root, root.appendingPathComponent("startup.json"))
    }

    private func makeAutomaticBackupFixture() throws -> (
        container: URL,
        journalRoot: URL,
        automaticBackupRoot: URL
    ) {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournal-AutomaticStartupBackup-\(UUID().uuidString)",
                isDirectory: true
            )
        let journalRoot = container.appendingPathComponent("journal", isDirectory: true)
        let automaticBackupRoot = container.appendingPathComponent("automatic", isDirectory: true)
        for directory in [journalRoot, automaticBackupRoot] {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
        return (container, journalRoot, automaticBackupRoot)
    }

    private func makeEntry(
        basename: String,
        title: String,
        isTrashed: Bool,
        mediaKey: String
    ) throws -> VersionedEntry {
        let locator = try StorageLocator(
            dateString: "2026-07-11",
            storageBasename: basename
        )
        let id = try EntryID.legacyCompatible(storageBasename: basename)
        let digest = String(repeating: "a", count: 64)
        let revision = try Revision.legacy(
            entryID: id,
            locator: locator,
            observedDigest: digest
        )
        let media = MediaRef(
            globalKey: mediaKey,
            creationDate: DateFormatting.day(from: "2026-07-11"),
            mediaType: .photo,
            filename: "cached.heic"
        )
        var sidecar = JournalSidecar(
            date: "2026-07-11",
            title: title,
            mediaRefs: [media],
            isTrashed: isTrashed,
            updatedAt: Date(timeIntervalSince1970: 1_783_756_800)
        )
        sidecar.entryID = basename
        let entry = JournalEntry(
            date: DateFormatting.day(from: "2026-07-11")!,
            body: "Cached body for \(title)",
            sidecar: sidecar,
            entryID: basename
        )
        return VersionedEntry(
            id: id,
            entry: entry,
            revision: revision,
            locator: locator
        )
    }
}
