import XCTest
@testable import LocalJournalCore

final class Phase2FirstInstallDraftCloudStoreTests: XCTestCase {
    func testDraftFromPreviousInstallationIsRecoveredByNewPublisher() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "a", count: 64)
        let oldStore = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "b", count: 64)
        )
        let newStore = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "c", count: 64)
        )
        let record = JournalFirstInstallDraftRecord(
            generation: 1,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-17")),
            title: "Survives reinstall",
            body: "The previous app sandbox is no longer required.",
            iCloudIdentityFingerprint: fingerprint
        )

        try oldStore.publish(
            records: [record],
            iCloudIdentityFingerprint: fingerprint
        )

        XCTAssertEqual(
            try newStore.loadAvailableRecords(
                iCloudIdentityFingerprint: fingerprint
            ),
            [record]
        )
    }

    func testNewestGenerationWinsAndRemovalFloorPreventsResurrection() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "d", count: 64)
        let firstStore = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "e", count: 64)
        )
        let secondStore = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "f", count: 64)
        )
        let cleanupStore = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "1", count: 64)
        )
        let entryID = EntryID()
        let first = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: Date(timeIntervalSince1970: 1_784_236_800),
            title: "Original",
            body: "Generation one",
            iCloudIdentityFingerprint: fingerprint,
            updatedAt: Date(timeIntervalSince1970: 1_784_236_800)
        )
        var second = first
        second.generation = 2
        second.body = "Generation two"
        second.updatedAt = first.updatedAt.addingTimeInterval(1)

        try firstStore.publish(
            records: [first],
            iCloudIdentityFingerprint: fingerprint
        )
        try secondStore.publish(
            records: [second],
            iCloudIdentityFingerprint: fingerprint
        )
        XCTAssertEqual(
            try cleanupStore.loadAvailableRecords(
                iCloudIdentityFingerprint: fingerprint
            ),
            [second]
        )

        try cleanupStore.recordRemoval(
            entryID: entryID,
            throughGeneration: 2,
            iCloudIdentityFingerprint: fingerprint
        )
        XCTAssertEqual(
            try cleanupStore.loadAvailableRecords(
                iCloudIdentityFingerprint: fingerprint
            ),
            []
        )
    }

    func testDifferentICloudIdentityCannotRecoverDraft() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let firstFingerprint = String(repeating: "2", count: 64)
        let otherFingerprint = String(repeating: "3", count: 64)
        let store = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "4", count: 64)
        )
        let record = JournalFirstInstallDraftRecord(
            generation: 1,
            date: Date(),
            title: "Account scoped",
            body: "Must not cross iCloud identities.",
            iCloudIdentityFingerprint: firstFingerprint
        )
        try store.publish(
            records: [record],
            iCloudIdentityFingerprint: firstFingerprint
        )

        XCTAssertEqual(
            try store.loadAvailableRecords(
                iCloudIdentityFingerprint: otherFingerprint
            ),
            []
        )
    }

    func testRepublishingUnchangedRecordsLeavesThePublisherFileUntouched() throws {
        // Every reconciliation pass republishes. Rewriting identical bytes
        // re-uploaded the file, woke peers into another pass, and raced the
        // recovery backup that captures the whole root.
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "5", count: 64)
        let store = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "6", count: 64)
        )
        var record = JournalFirstInstallDraftRecord(
            generation: 1,
            date: Date(timeIntervalSince1970: 1_784_236_800),
            title: "Steady",
            body: "Unchanged between passes.",
            iCloudIdentityFingerprint: fingerprint,
            updatedAt: Date(timeIntervalSince1970: 1_784_236_800)
        )
        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        let firstInode = try inode(of: store.publisherURL)

        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        XCTAssertEqual(try inode(of: store.publisherURL), firstInode)

        record.generation = 2
        record.body = "Edited."
        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        XCTAssertNotEqual(try inode(of: store.publisherURL), firstInode)
        XCTAssertEqual(
            try store.loadAvailableRecords(iCloudIdentityFingerprint: fingerprint),
            [record]
        )
    }

    private func inode(of url: URL) throws -> UInt64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.systemFileNumber] as? NSNumber).uint64Value
    }

    func testRecoveryCopyIsProtectedOnlyOnceICloudReportsItUploaded() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "5", count: 64)
        let reported = UploadStateBox()
        let store = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "6", count: 64),
            uploadStateReader: { _ in reported.value }
        )
        // Nothing written yet: there is no copy to protect anything.
        reported.value = .init(isUbiquitous: true, isUploaded: true, uploadError: nil)
        XCTAssertFalse(store.isPublisherUploaded())

        try store.publish(
            records: [
                JournalFirstInstallDraftRecord(
                    generation: 1,
                    date: try XCTUnwrap(DateFormatting.day(from: "2026-09-10")),
                    title: "Offline",
                    body: "Written in airplane mode.",
                    iCloudIdentityFingerprint: fingerprint
                ),
            ],
            iCloudIdentityFingerprint: fingerprint
        )
        reported.value = .init(isUbiquitous: true, isUploaded: false, uploadError: nil)
        XCTAssertFalse(store.isPublisherUploaded())
        reported.value = .init(
            isUbiquitous: true,
            isUploaded: false,
            uploadError: "iCloud storage is full."
        )
        XCTAssertFalse(store.isPublisherUploaded())
        reported.value = .init(isUbiquitous: false, isUploaded: true, uploadError: nil)
        XCTAssertFalse(store.isPublisherUploaded())
        reported.value = nil
        XCTAssertFalse(store.isPublisherUploaded())
        reported.value = .init(isUbiquitous: true, isUploaded: true, uploadError: nil)
        XCTAssertTrue(store.isPublisherUploaded())
    }

    func testUnchangedPublishLeavesThePublisherFileUntouched() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "7", count: 64)
        let store = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "8", count: 64)
        )
        var record = JournalFirstInstallDraftRecord(
            generation: 1,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-09-11")),
            title: "Stable",
            body: "Republishing the same payload must not re-upload it.",
            iCloudIdentityFingerprint: fingerprint,
            updatedAt: Date(timeIntervalSince1970: 1_790_100_000)
        )
        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        let marker = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes(
            [.modificationDate: marker],
            ofItemAtPath: store.publisherURL.path
        )

        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        XCTAssertEqual(try modificationDate(of: store.publisherURL), marker)

        record.generation = 2
        record.body += " Now changed."
        try store.publish(records: [record], iCloudIdentityFingerprint: fingerprint)
        XCTAssertNotEqual(try modificationDate(of: store.publisherURL), marker)
    }

    func testPublisherHoldsAsManyDraftsAsTheLocalStore() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "9", count: 64)
        let publisher = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "a", count: 64)
        )
        let reader = try JournalFirstInstallDraftCloudStore(
            rootURL: root,
            publisherIdentityDigest: String(repeating: "b", count: 64)
        )
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-09-12"))
        let records = (0..<40).map { index in
            JournalFirstInstallDraftRecord(
                generation: 1,
                date: date,
                title: "Trip day \(index)",
                body: "Written while syncing was blocked.",
                iCloudIdentityFingerprint: fingerprint
            )
        }
        try publisher.publish(records: records, iCloudIdentityFingerprint: fingerprint)
        XCTAssertEqual(
            try reader.loadAvailableRecords(iCloudIdentityFingerprint: fingerprint).count,
            40
        )
    }

    private func modificationDate(of url: URL) throws -> Date? {
        try FileManager.default.attributesOfItem(atPath: url.path)[
            .modificationDate
        ] as? Date
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LocalJournal-CloudDrafts-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return root
    }
}

private final class UploadStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: JournalICloudUploadScanner.FileUploadState?

    var value: JournalICloudUploadScanner.FileUploadState? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
