import Foundation
import XCTest
@testable import LocalJournalCore

/// A draft record can outlive its commit to the iCloud journal for a long
/// time. Only drafts whose writing is not in iCloud anywhere may be reported
/// as "only on this iPhone" (follow-up to issue #4).
final class FirstInstallDraftLocalOnlyTests: XCTestCase {
    private func committedFixture() throws -> (JournalFirstInstallDraftRecord, VersionedEntry) {
        let dateString = "2026-09-19"
        let date = try XCTUnwrap(DateFormatting.day(from: dateString))
        let entryID = EntryID()
        let locator = try StorageLocator.current(entryID: entryID, dateString: dateString)
        let digest = String(repeating: "c", count: 64)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 1,
                writerID: "local-only-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        var record = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 3,
            date: date,
            title: "Coast day 9",
            body: "Nice to Monaco by car."
        )
        record.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
            storageID: locator.storageBasename,
            revision: revision
        )
        let canonical = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: date,
                body: record.body,
                sidecar: JournalSidecar(
                    date: dateString,
                    title: record.title,
                    logicalEntryID: entryID
                ),
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
        return (record, canonical)
    }

    func testDraftCommittedWithMatchingContentIsNotLocalOnly() throws {
        let (record, canonical) = try committedFixture()
        XCTAssertFalse(
            record.isOnlyOnThisDevice(committedCanonical: canonical, hasCurrentCloudRecoveryCopy: false)
        )
    }

    func testDraftEditedAfterItsCommitIsLocalOnly() throws {
        var (record, canonical) = try committedFixture()
        record.body += " Then Roquebrune."
        XCTAssertTrue(
            record.isOnlyOnThisDevice(committedCanonical: canonical, hasCurrentCloudRecoveryCopy: false)
        )
        canonical.entry.body = record.body
        XCTAssertFalse(
            record.isOnlyOnThisDevice(committedCanonical: canonical, hasCurrentCloudRecoveryCopy: false)
        )
    }

    func testUncommittedDraftIsLocalOnlyUntilItHasARecoveryCopy() throws {
        var (record, _) = try committedFixture()
        record.canonicalCommit = nil
        XCTAssertTrue(record.isOnlyOnThisDevice(committedCanonical: nil, hasCurrentCloudRecoveryCopy: false))
        XCTAssertFalse(record.isOnlyOnThisDevice(committedCanonical: nil, hasCurrentCloudRecoveryCopy: true))
    }

    func testEmptyOrTrashedDraftsAreNeverReported() throws {
        var (record, _) = try committedFixture()
        record.canonicalCommit = nil
        var empty = record
        empty.title = ""
        empty.body = ""
        XCTAssertFalse(empty.isOnlyOnThisDevice(committedCanonical: nil, hasCurrentCloudRecoveryCopy: false))
        var trashed = record
        trashed.isTrashed = true
        XCTAssertFalse(trashed.isOnlyOnThisDevice(committedCanonical: nil, hasCurrentCloudRecoveryCopy: false))
    }

    // MARK: Paused-edit checkpoints of existing entries

    private func checkpoint(
        for canonical: VersionedEntry,
        title: String,
        body: String,
        baseRevision: Revision?
    ) -> JournalDraftRecoveryRecord {
        JournalDraftRecoveryRecord(
            rootID: JournalRootID(identityMaterial: "local-only-checkpoint-test"),
            editorInstanceID: UUID(),
            generation: 2,
            entryID: canonical.id,
            date: canonical.entry.date,
            title: title,
            body: body,
            baseRevision: baseRevision
        )
    }

    func testPausedEditOfAnExistingEntryIsLocalOnlyUntilTheEntryHoldsIt() throws {
        let (_, canonical) = try committedFixture()
        let edit = checkpoint(
            for: canonical,
            title: canonical.entry.sidecar.title,
            body: canonical.entry.body + " Added while writing was paused.",
            baseRevision: canonical.revision
        )
        XCTAssertTrue(edit.holdsWritingMissingFrom(canonical: canonical, conflictCopy: nil))
        XCTAssertTrue(edit.isExactBaseEdit(of: canonical))

        var promoted = canonical
        promoted.entry.body = edit.body
        XCTAssertFalse(edit.holdsWritingMissingFrom(canonical: promoted, conflictCopy: nil))
        XCTAssertFalse(edit.isExactBaseEdit(of: promoted))

        // Kept as this lineage's conflict copy: in iCloud, not local-only.
        var conflictCopy = promoted
        conflictCopy.id = EntryID.recoveryConflictCopy(editorInstanceID: edit.editorInstanceID)
        XCTAssertFalse(
            edit.holdsWritingMissingFrom(canonical: canonical, conflictCopy: conflictCopy)
        )
    }

    func testOnlyACheckpointOnTheCurrentRevisionIsPromotedWithoutAsking() throws {
        let (_, canonical) = try committedFixture()
        let unsaved = canonical.entry.body + " More."
        XCTAssertFalse(
            checkpoint(for: canonical, title: "Coast day 9", body: unsaved, baseRevision: nil)
                .isExactBaseEdit(of: canonical)
        )
        let digest = String(repeating: "d", count: 64)
        let otherRevision = try Revision(
            entryID: canonical.id,
            locator: canonical.locator,
            persistedRevision: PersistedRevision(
                sequence: 2,
                writerID: "local-only-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        let stale = checkpoint(
            for: canonical,
            title: "Coast day 9",
            body: unsaved,
            baseRevision: otherRevision
        )
        // Still unsaved writing, but typed on another base: the user decides.
        XCTAssertTrue(stale.holdsWritingMissingFrom(canonical: canonical, conflictCopy: nil))
        XCTAssertFalse(stale.isExactBaseEdit(of: canonical))

        var cleanMarker = checkpoint(
            for: canonical,
            title: "Coast day 9",
            body: unsaved,
            baseRevision: canonical.revision
        )
        cleanMarker = JournalDraftRecoveryRecord(
            rootID: cleanMarker.rootID,
            editorInstanceID: cleanMarker.editorInstanceID,
            generation: cleanMarker.generation,
            entryID: cleanMarker.entryID,
            date: cleanMarker.date,
            title: cleanMarker.title,
            body: cleanMarker.body,
            baseRevision: cleanMarker.baseRevision,
            marksCleanBaseline: true
        )
        XCTAssertFalse(cleanMarker.holdsWritingMissingFrom(canonical: canonical, conflictCopy: nil))
    }

    func testCheckpointMatchesAnEntryWhoseTitleComesFromItsHeading() throws {
        let (_, canonical) = try committedFixture()
        var headed = canonical
        headed.entry.sidecar.title = ""
        headed.entry.body = "# Monaco\n\nNice to Monaco by car."
        let loadedByEditor = checkpoint(
            for: headed,
            title: "Monaco",
            body: "Nice to Monaco by car.",
            baseRevision: headed.revision
        )
        XCTAssertTrue(loadedByEditor.hasSameText(as: headed.entry))
        XCTAssertFalse(loadedByEditor.holdsWritingMissingFrom(canonical: headed, conflictCopy: nil))
    }

    func testFilesCountAsUploadedOnlyOnICloudsPositiveReport() {
        let markdown = URL(fileURLWithPath: "/journal/entries/a.md")
        let sidecar = URL(fileURLWithPath: "/journal/entries/a.json")
        typealias State = JournalICloudUploadScanner.FileUploadState
        func uploaded(_ states: [URL: State]) -> Bool {
            JournalICloudUploadScanner.filesAreUploaded([markdown, sidecar]) { states[$0] }
        }
        let done = State(isUbiquitous: true, isUploaded: true, uploadError: nil)
        let pending = State(isUbiquitous: true, isUploaded: false, uploadError: nil)
        let local = State(isUbiquitous: false, isUploaded: true, uploadError: nil)
        let failed = State(isUbiquitous: true, isUploaded: true, uploadError: "Full")
        XCTAssertTrue(uploaded([markdown: done, sidecar: done]))
        XCTAssertFalse(uploaded([markdown: done, sidecar: pending]))
        XCTAssertFalse(uploaded([markdown: done]))
        XCTAssertFalse(uploaded([markdown: local, sidecar: done]))
        XCTAssertFalse(uploaded([markdown: failed, sidecar: done]))
        XCTAssertFalse(JournalICloudUploadScanner.filesAreUploaded([]) { _ in done })
    }
}
