import Foundation
import XCTest
@testable import LocalJournalCore

final class Phase2TimelineCatalogTests: XCTestCase {
    func testLegacyIndexesExposeSanitizedInventoryWithoutScanningEntries() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let store = JournalStore(rootURL: fixture, deviceName: "index-test")
        let active = #"{"dates":["2026-07-17","invalid","2026-07-16","2026-07-17"]}"#
        let trash = #"{"dates":["2026-07-15","../escape"]}"#
        try XCTUnwrap(active.data(using: .utf8)).write(
            to: store.entriesIndexURL(),
            options: .atomic
        )
        try XCTUnwrap(trash.data(using: .utf8)).write(
            to: store.trashedEntriesIndexURL(),
            options: .atomic
        )

        XCTAssertEqual(
            try store.loadActiveEntryIndexStorageIDs(),
            ["2026-07-17", "2026-07-16"]
        )
        XCTAssertEqual(
            try store.loadTrashedEntryIndexStorageIDs(),
            ["2026-07-15"]
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: store.entriesRootURL().path
            )
        )
    }

    func testCatalogRoundTripKeepsOutlineAndExcludesMediaPayloads() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let entry = try makeVersionedEntry(mediaCount: 3)
        let store = JournalTimelineCatalogStore(rootURL: fixture)

        let published = try store.publish(
            snapshot: JournalSnapshot(active: [entry], trash: []),
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let loaded = try XCTUnwrap(store.load())

        XCTAssertEqual(loaded, published)
        XCTAssertEqual(loaded.active.first?.mediaCount, 3)
        XCTAssertTrue(loaded.active.first?.placeholderEntry.sidecar.mediaRefs.isEmpty == true)
        XCTAssertLessThanOrEqual(
            loaded.active.first?.bodyPreview.count ?? .max,
            JournalTimelineCatalogEntry.maximumPreviewCharacters
        )
    }

    func testCatalogRejectsTamperedPayload() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let store = JournalTimelineCatalogStore(rootURL: fixture)
        _ = try store.publish(
            snapshot: JournalSnapshot(active: [try makeVersionedEntry()], trash: [])
        )
        var data = try Data(contentsOf: store.catalogURL)
        let needle = Data("Catalog title".utf8)
        let replacement = Data("Tampered title".utf8)
        let range = try XCTUnwrap(data.range(of: needle))
        data.replaceSubrange(range, with: replacement)
        try data.write(to: store.catalogURL, options: .atomic)

        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? JournalTimelineCatalogError, .invalidCatalog)
        }
    }

    func testCatalogPublisherRefusesToRecreateMissingCanonicalRoot() throws {
        let fixture = try makeFixture()
        try FileManager.default.removeItem(at: fixture)
        let store = JournalTimelineCatalogStore(rootURL: fixture)

        XCTAssertThrowsError(
            try store.publish(
                snapshot: JournalSnapshot(
                    active: [try makeVersionedEntry()],
                    trash: []
                )
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalTimelineCatalogError,
                .invalidCatalog
            )
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.path))
    }

    private func makeFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalJournal-Catalog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeVersionedEntry(mediaCount: Int = 0) throws -> VersionedEntry {
        let id = EntryID()
        let locator = try StorageLocator.current(entryID: id, dateString: "2026-07-17")
        let digest = String(repeating: "a", count: 64)
        let operationID = UUID()
        let persisted = PersistedRevision(
            sequence: 1,
            writerID: "catalog-test",
            operationID: operationID,
            observedDigest: digest
        )
        let revision = try Revision(
            entryID: id,
            locator: locator,
            persistedRevision: persisted,
            observedDigest: digest
        )
        let refs = (0..<mediaCount).map { index in
            MediaRef(
                globalKey: "catalog-media-\(index)",
                creationDate: Date(timeIntervalSince1970: 1_700_000_000),
                mediaType: .photo,
                filename: "catalog-media-\(index).heic"
            )
        }
        let sidecar = JournalSidecar(
            schemaVersion: JournalSidecar.latestSupportedSchemaVersion,
            entryID: locator.storageBasename,
            date: locator.dateString,
            title: "Catalog title",
            mediaRefs: refs,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            logicalEntryID: id,
            revision: persisted,
            markdownBodyDigest: digest
        )
        return VersionedEntry(
            id: id,
            entry: JournalEntry(
                date: Date(timeIntervalSince1970: 1_689_552_000),
                body: String(repeating: "Long catalog body. ", count: 40),
                sidecar: sidecar,
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
    }
}
