import XCTest
@testable import LocalJournalCore

final class Phase2FirstInstallDraftStoreTests: XCTestCase {
    func testRoundTripAndGenerationAwareRemoval() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let pinnedMedia = MediaRef(
            globalKey: "first-install:pinned",
            mediaType: .photo,
            filename: "pinned.heic"
        )
        let hiddenMedia = MediaRef(
            globalKey: "first-install:hidden",
            mediaType: .video,
            filename: "hidden.mov"
        )
        let createdAt = Date(timeIntervalSince1970: 1_784_092_845)
        let first = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-16")),
            title: "Available immediately",
            body: "Saved before iCloud is mounted",
            pinnedMedia: [pinnedMedia],
            hiddenMedia: [hiddenMedia],
            mediaRefs: [pinnedMedia, hiddenMedia],
            iCloudIdentityFingerprint: String(repeating: "a", count: 64),
            createdAt: createdAt
        )

        XCTAssertEqual(try store.save(first), .saved)
        XCTAssertEqual(try store.loadAll(), [first])
        XCTAssertEqual(
            try store.remove(entryID: entryID, throughGeneration: 0),
            .retainedNewer(latestGeneration: 1)
        )

        var second = first
        second.generation = 2
        second.body = "Newer text must survive stale promotion cleanup"
        second.updatedAt = first.updatedAt.addingTimeInterval(1)
        XCTAssertEqual(try store.save(second), .saved)
        var strippedByOlderBuild = second
        strippedByOlderBuild.generation = 3
        strippedByOlderBuild.body = "A mixed-version save must retain creation origin"
        strippedByOlderBuild.createdAt = nil
        strippedByOlderBuild.updatedAt = second.updatedAt.addingTimeInterval(1)
        XCTAssertEqual(try store.save(strippedByOlderBuild), .saved)
        let preserved = try XCTUnwrap(store.loadAll().first)
        XCTAssertEqual(preserved.createdAt, createdAt)
        XCTAssertEqual(preserved.generation, 3)
        XCTAssertEqual(
            try store.save(first),
            .ignoredStale(latestGeneration: 3)
        )
        XCTAssertEqual(
            try store.remove(entryID: entryID, throughGeneration: 2),
            .retainedNewer(latestGeneration: 3)
        )
        XCTAssertEqual(
            try store.remove(entryID: entryID, throughGeneration: 3),
            .removed
        )
        XCTAssertEqual(try store.loadAll(), [])
    }

    func testLegacyTextOnlyRecordDecodesWithEmptyMedia() throws {
        let entryID = EntryID()
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-15"))
        let updatedAt = Date(timeIntervalSince1970: 1_784_092_800)
        let json = """
        {
          "entryID": "\(entryID.description)",
          "generation": 1,
          "dateReferenceBits": \(date.timeIntervalSinceReferenceDate.bitPattern),
          "title": "Legacy text",
          "body": "Still recoverable",
          "updatedAtReferenceBits": \(updatedAt.timeIntervalSinceReferenceDate.bitPattern)
        }
        """

        let decoded = try JSONDecoder().decode(
            JournalFirstInstallDraftRecord.self,
            from: try XCTUnwrap(json.data(using: .utf8))
        )

        XCTAssertEqual(decoded.entryID, entryID)
        XCTAssertEqual(decoded.mediaRefs, [])
        XCTAssertEqual(decoded.pinnedMedia, [])
        XCTAssertEqual(decoded.hiddenMedia, [])
        XCTAssertFalse(decoded.isTrashed)
        XCTAssertNil(decoded.canonicalCommit)
        XCTAssertNil(decoded.createdAt)
        XCTAssertTrue(decoded.hasUserVisibleContent)
    }

    func testCanonicalCommitRetainsPayloadAndCannotOverwriteNewerEditorText() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-17"))
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-17"
        )
        let digest = String(repeating: "d", count: 64)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 1,
                writerID: "first-install-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        let original = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: date,
            title: "Never disappear",
            body: "Keep this complete payload until iCloud receive confirms it."
        )
        XCTAssertEqual(try store.save(original), .saved)

        let committed = try XCTUnwrap(
            store.markCanonicalCommit(
                entryID: entryID,
                expectedGeneration: 1,
                storageID: locator.storageBasename,
                revision: revision
            )
        )
        XCTAssertEqual(committed.generation, 2)
        XCTAssertEqual(committed.title, original.title)
        XCTAssertEqual(committed.body, original.body)
        XCTAssertEqual(committed.canonicalCommit?.storageID, locator.storageBasename)
        XCTAssertEqual(committed.canonicalCommit?.revision, revision)

        let edited = try store.update(
            entryID: entryID,
            date: date,
            body: "Newer editor text must win after the canonical commit."
        )
        XCTAssertEqual(edited.generation, 3)
        XCTAssertNil(edited.canonicalCommit)
        XCTAssertNil(edited.createdAt)

        let staleCommit = try XCTUnwrap(
            store.markCanonicalCommit(
                entryID: entryID,
                expectedGeneration: 2,
                storageID: locator.storageBasename,
                revision: revision
            )
        )
        XCTAssertEqual(staleCommit, edited)
        XCTAssertEqual(try store.loadAll(), [edited])

        let rebound = try XCTUnwrap(
            store.markCanonicalCommit(
                entryID: entryID,
                expectedGeneration: edited.generation,
                storageID: locator.storageBasename,
                revision: revision
            )
        )
        let exactBase = try XCTUnwrap(rebound.canonicalCommit)
        let sequentialEdit = try store.update(
            entryID: entryID,
            date: date,
            body: "A mounted editor can retain its exact CAS base.",
            preservingCanonicalCommit: exactBase
        )
        XCTAssertEqual(sequentialEdit.canonicalCommit, exactBase)

        let conservativeEdit = try store.update(
            entryID: entryID,
            date: date,
            body: "A general update still clears ancestry evidence."
        )
        XCTAssertNil(conservativeEdit.canonicalCommit)
    }

    func testCanonicalCommitRejectsInvalidStorageIDWithoutMutatingDraft() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-17"))
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: "2026-07-17"
        )
        let digest = String(repeating: "e", count: 64)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 1,
                writerID: "first-install-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        let original = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: date,
            title: "Recoverable",
            body: "Invalid cloud evidence must not change this draft."
        )
        XCTAssertEqual(try store.save(original), .saved)

        XCTAssertThrowsError(
            try store.markCanonicalCommit(
                entryID: entryID,
                expectedGeneration: 1,
                storageID: "../outside",
                revision: revision
            )
        ) { error in
            XCTAssertEqual(
                error as? JournalFirstInstallDraftError,
                .invalidRecord
            )
        }
        XCTAssertEqual(try store.loadAll(), [original])
    }

    func testTrashStateRoundTripsAndSurvivesLaterDraftUpdates() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-17"))
        let createdAt = Date(timeIntervalSince1970: 1_784_179_245)

        let initial = try store.update(
            entryID: entryID,
            date: date,
            title: "Recoverable",
            body: "Local Trash must remain durable.",
            updatedAt: createdAt
        )
        XCTAssertEqual(initial.createdAt, createdAt)
        let trashed = try store.update(
            entryID: entryID,
            date: date,
            isTrashed: true,
            updatedAt: createdAt.addingTimeInterval(60)
        )
        XCTAssertTrue(trashed.isTrashed)
        XCTAssertEqual(trashed.createdAt, createdAt)

        let textUpdated = try store.update(
            entryID: entryID,
            date: date,
            body: "A later autosave must not restore the entry.",
            updatedAt: createdAt.addingTimeInterval(120)
        )
        XCTAssertTrue(textUpdated.isTrashed)
        XCTAssertEqual(textUpdated.createdAt, createdAt)

        let mediaUpdated = try store.updateMedia(
            entryID: entryID,
            date: date,
            mutations: [.add(refs: [MediaRef(globalKey: "trash:media")])],
            updatedAt: createdAt.addingTimeInterval(180)
        )
        XCTAssertTrue(mediaUpdated.isTrashed)
        XCTAssertEqual(mediaUpdated.createdAt, createdAt)
        XCTAssertEqual(try store.loadAll(), [mediaUpdated])
    }

    func testMediaOnlyDraftIsVisibleAndRejectsInvalidOrganization() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let ref = MediaRef(globalKey: "first-install:only-media")
        let mediaOnly = JournalFirstInstallDraftRecord(
            generation: 1,
            date: Date(),
            title: "",
            body: "",
            mediaRefs: [ref]
        )
        XCTAssertTrue(mediaOnly.hasUserVisibleContent)
        XCTAssertEqual(try store.save(mediaOnly), .saved)

        var invalid = mediaOnly
        invalid.entryID = EntryID()
        invalid.pinnedMedia = [
            MediaRef(globalKey: "first-install:not-in-media-refs")
        ]
        XCTAssertThrowsError(try store.save(invalid)) { error in
            XCTAssertEqual(
                error as? JournalFirstInstallDraftError,
                .invalidRecord
            )
        }
    }

    func testConcurrentTextAndMediaUpdatesRebaseWithoutLostFields() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let date = Date()
        _ = try store.update(
            entryID: entryID,
            date: date,
            title: "Initial",
            body: "Initial body"
        )

        DispatchQueue.concurrentPerform(iterations: 40) { index in
            if index.isMultiple(of: 2) {
                _ = try? store.update(
                    entryID: entryID,
                    date: date,
                    title: "Text generation \(index)",
                    body: "Body generation \(index)"
                )
            } else {
                let ref = MediaRef(
                    globalKey: "first-install:concurrent:\(index)"
                )
                _ = try? store.updateMedia(
                    entryID: entryID,
                    date: date,
                    mutations: [.add(refs: [ref])]
                )
            }
        }

        let result = try XCTUnwrap(store.loadAll().first)
        XCTAssertTrue(result.title.hasPrefix("Text generation"))
        XCTAssertTrue(result.body.hasPrefix("Body generation"))
        XCTAssertEqual(result.mediaRefs.count, 20)
        XCTAssertEqual(result.pinnedMedia.count, 20)
        XCTAssertEqual(result.hiddenMedia, [])
        XCTAssertEqual(result.generation, 41)
    }

    func testSameDayDraftsKeepDistinctEntryIdentities() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-16"))
        let firstID = EntryID()
        let secondID = EntryID()

        _ = try store.update(
            entryID: firstID,
            date: date,
            title: "First",
            body: "First same-day draft"
        )
        _ = try store.update(
            entryID: secondID,
            date: date,
            title: "Second",
            body: "Second same-day draft"
        )

        let records = try store.loadAll()
        XCTAssertEqual(Set(records.map(\.entryID)), [firstID, secondID])
        XCTAssertTrue(records.allSatisfy {
            Calendar.current.isDate($0.date, inSameDayAs: date)
        })
    }

    func testCanonicalDispositionNeverConflatesSameIDTextDivergence() throws {
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-07-16"))
        let ref = MediaRef(globalKey: "first-install:promotion-media")
        let record = JournalFirstInstallDraftRecord(
            generation: 1,
            date: date,
            title: "Offline title",
            body: "Offline body",
            pinnedMedia: [ref],
            mediaRefs: [ref]
        )
        let complete = JournalEntry(
            date: date,
            body: "Offline body",
            sidecar: JournalSidecar(
                date: DateFormatting.dayString(from: date),
                title: "Offline title",
                pinnedMedia: [ref],
                mediaRefs: [ref]
            )
        )
        let missingMedia = JournalEntry(
            date: date,
            body: "Offline body",
            sidecar: JournalSidecar(
                date: DateFormatting.dayString(from: date),
                title: "Offline title"
            )
        )
        let divergent = JournalEntry(
            date: date,
            body: "Newer canonical body",
            sidecar: JournalSidecar(
                date: DateFormatting.dayString(from: date),
                title: "Canonical title"
            )
        )

        XCTAssertEqual(
            record.canonicalDisposition(against: complete),
            .alreadySynchronized
        )
        XCTAssertEqual(
            record.canonicalDisposition(against: missingMedia),
            .mergeMissingMedia
        )
        XCTAssertEqual(
            record.canonicalDisposition(against: divergent),
            .preserveAsConflictCopy
        )

        let createdAt = Date(timeIntervalSince1970: 1_784_179_245.75)
        var timestampedRecord = record
        timestampedRecord.createdAt = createdAt
        var matchingTimestamp = complete
        matchingTimestamp.sidecar.createdAt = Date(
            timeIntervalSince1970: 1_784_179_245
        )
        XCTAssertEqual(
            timestampedRecord.canonicalDisposition(against: matchingTimestamp),
            .alreadySynchronized
        )
        XCTAssertEqual(
            timestampedRecord.canonicalDisposition(against: complete),
            .preserveAsConflictCopy
        )
    }

    func testExactCanonicalCommitBridgesOnlyLegacyCreatedAtProjectionGap() throws {
        let dateString = "2026-07-16"
        let date = try XCTUnwrap(DateFormatting.day(from: dateString))
        let entryID = EntryID()
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let digest = String(repeating: "a", count: 64)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 1,
                writerID: "first-install-created-at-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        var record = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 2,
            date: date,
            title: "Committed title",
            body: "Committed body",
            createdAt: Date(timeIntervalSince1970: 1_784_179_245.75)
        )
        record.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
            storageID: locator.storageBasename,
            revision: revision
        )
        let legacyProjection = VersionedEntry(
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

        XCTAssertEqual(
            record.canonicalDispositionAgainstCommittedVersion(
                legacyProjection
            ),
            .alreadySynchronized
        )

        var divergent = legacyProjection
        divergent.entry.body = "A different canonical edit"
        XCTAssertEqual(
            record.canonicalDispositionAgainstCommittedVersion(divergent),
            .updateExactCommittedBase
        )

        var unverified = record
        unverified.canonicalCommit = nil
        XCTAssertEqual(
            unverified.canonicalDispositionAgainstCommittedVersion(
                legacyProjection
            ),
            .preserveAsConflictCopy
        )

        let changedDigest = String(repeating: "b", count: 64)
        divergent.revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 2,
                writerID: "other-canonical-writer",
                operationID: UUID(),
                observedDigest: changedDigest
            ),
            observedDigest: changedDigest
        )
        XCTAssertEqual(
            record.canonicalDispositionAgainstCommittedVersion(divergent),
            .preserveAsConflictCopy
        )
    }

    func testRejectsInvalidIdentityFingerprintAndSameGenerationRewrite() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let record = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: Date(),
            title: "Original",
            body: "Body",
            iCloudIdentityFingerprint: String(repeating: "b", count: 64)
        )
        XCTAssertEqual(try store.save(record), .saved)

        var rewritten = record
        rewritten.title = "Same generation, different bytes"
        XCTAssertThrowsError(try store.save(rewritten)) { error in
            XCTAssertEqual(error as? JournalFirstInstallDraftError, .invalidRecord)
        }

        var invalidFingerprint = record
        invalidFingerprint.entryID = EntryID()
        invalidFingerprint.iCloudIdentityFingerprint = "not-a-fingerprint"
        XCTAssertThrowsError(try store.save(invalidFingerprint)) { error in
            XCTAssertEqual(error as? JournalFirstInstallDraftError, .invalidRecord)
        }
    }

    func testIdentityBindingNeverOverwritesANewerEditorGeneration() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let entryID = EntryID()
        let first = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 1,
            date: try XCTUnwrap(DateFormatting.day(from: "2026-07-16")),
            title: "First",
            body: "Older text",
            updatedAt: Date(timeIntervalSince1970: 1_784_232_000)
        )
        XCTAssertEqual(try store.save(first), .saved)

        let fingerprint = String(repeating: "c", count: 64)
        let bound = try XCTUnwrap(
            store.bindICloudIdentityFingerprint(
                entryID: entryID,
                expectedGeneration: 1,
                fingerprint: fingerprint
            )
        )
        XCTAssertEqual(bound.generation, 2)
        XCTAssertEqual(bound.iCloudIdentityFingerprint, fingerprint)

        var newer = bound
        newer.generation = 3
        newer.body = "Newer editor text"
        newer.updatedAt = bound.updatedAt.addingTimeInterval(1)
        XCTAssertEqual(try store.save(newer), .saved)

        let staleBinding = try XCTUnwrap(
            store.bindICloudIdentityFingerprint(
                entryID: entryID,
                expectedGeneration: 2,
                fingerprint: fingerprint
            )
        )
        XCTAssertEqual(staleBinding, newer)
        XCTAssertEqual(try store.loadAll(), [newer])
    }

    func testConflictCopyIdentityIsStableAndDistinct() {
        let draftID = EntryID()
        let first = EntryID.firstInstallDraftConflictCopy(draftEntryID: draftID)
        let second = EntryID.firstInstallDraftConflictCopy(draftEntryID: draftID)

        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, draftID)
        XCTAssertNotEqual(
            first,
            EntryID.firstInstallDraftConflictCopy(draftEntryID: EntryID())
        )
    }

    func testCommitReceiptRecordsItsGenerationAndCompletesLegacyReceipts() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let (record, version) = try committedVersionFixture(
            title: "Receipt",
            body: "Committed text."
        )
        var legacy = record
        legacy.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
            storageID: version.locator.storageBasename,
            revision: version.revision
        )
        XCTAssertEqual(try store.save(legacy), .saved)
        XCTAssertFalse(legacy.isUnchangedSinceCanonicalCommit)

        let completed = try XCTUnwrap(
            store.markCanonicalCommit(
                entryID: legacy.entryID,
                expectedGeneration: legacy.generation,
                storageID: version.locator.storageBasename,
                revision: version.revision
            )
        )
        XCTAssertEqual(completed.generation, legacy.generation + 1)
        XCTAssertEqual(
            completed.canonicalCommit?.recordGeneration,
            completed.generation
        )
        XCTAssertTrue(completed.isUnchangedSinceCanonicalCommit)

        let repeated = try XCTUnwrap(
            store.markCanonicalCommit(
                entryID: legacy.entryID,
                expectedGeneration: completed.generation,
                storageID: version.locator.storageBasename,
                revision: version.revision
            )
        )
        XCTAssertEqual(repeated, completed)

        // A later sequential edit keeps the receipt but is no longer the
        // committed content.
        let edited = try store.update(
            entryID: legacy.entryID,
            date: legacy.date,
            body: "Edited after the commit.",
            preservingCanonicalCommit: completed.canonicalCommit
        )
        XCTAssertEqual(edited.canonicalCommit, completed.canonicalCommit)
        XCTAssertFalse(edited.isUnchangedSinceCanonicalCommit)
    }

    func testUnchangedDraftIsSupersededByANewerCanonicalRevision() throws {
        var (record, version) = try committedVersionFixture(
            title: "Day 4",
            body: "Written on the iPhone."
        )
        record.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
            storageID: version.locator.storageBasename,
            revision: version.revision,
            recordGeneration: record.generation
        )
        XCTAssertEqual(
            record.canonicalDispositionAgainstCommittedVersion(version),
            .alreadySynchronized
        )

        // The entry was then edited elsewhere (or starred, or its media
        // refreshed): a newer revision of the same pair.
        var newer = version
        newer.entry.body = "Rewritten on the Mac."
        newer.revision = try revision(
            for: version,
            sequence: 2,
            digestCharacter: "e"
        )
        XCTAssertEqual(
            record.canonicalDispositionAgainstCommittedVersion(newer),
            .supersededByCanonical
        )
        XCTAssertFalse(
            record.isOnlyOnThisDevice(
                committedCanonical: newer,
                hasCurrentCloudRecoveryCopy: false
            )
        )

        // Text changed on this device after the commit is a real conflict.
        var editedLocally = record
        editedLocally.generation += 1
        editedLocally.body = "Also edited on the iPhone."
        XCTAssertEqual(
            editedLocally.canonicalDispositionAgainstCommittedVersion(newer),
            .preserveAsConflictCopy
        )
        XCTAssertEqual(
            editedLocally.canonicalDispositionAgainstCommittedVersion(version),
            .updateExactCommittedBase
        )

        // A receipt from an older build cannot prove the draft is unchanged.
        var legacy = record
        legacy.canonicalCommit?.recordGeneration = nil
        XCTAssertEqual(
            legacy.canonicalDispositionAgainstCommittedVersion(newer),
            .preserveAsConflictCopy
        )
    }

    func testStoreHoldsWellBeyondThirtyTwoDraftsAndReportsCapacity() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = JournalFirstInstallDraftStore(url: fixture.url)
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-09-01"))
        let capacity = JournalFirstInstallDraftStore.maximumRecordCount
        XCTAssertGreaterThan(capacity, 32)
        for index in 0..<capacity {
            _ = try store.update(
                entryID: EntryID(),
                date: date,
                title: "Day \(index)",
                body: "Body \(index)"
            )
        }
        XCTAssertEqual(try store.loadAll().count, capacity)
        XCTAssertThrowsError(
            try store.update(entryID: EntryID(), date: date, title: "One more")
        ) { error in
            XCTAssertEqual(
                error as? JournalFirstInstallDraftError,
                .capacityExceeded
            )
        }
    }

    func testMergingNeverReplacesANewerGenerationOrDropsAnUnseenRecord() throws {
        let date = try XCTUnwrap(DateFormatting.day(from: "2026-09-02"))
        let shared = EntryID()
        let olderOnDisk = JournalFirstInstallDraftRecord(
            entryID: shared,
            generation: 4,
            date: date,
            title: "Draft",
            body: "Generation four",
            updatedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        var newerInMemory = olderOnDisk
        newerInMemory.generation = 5
        newerInMemory.body = "Generation five typed while the read was in flight"
        newerInMemory.updatedAt = olderOnDisk.updatedAt.addingTimeInterval(1)
        let createdAfterRead = JournalFirstInstallDraftRecord(
            generation: 1,
            date: date,
            title: "New",
            body: "Created after the read",
            updatedAt: olderOnDisk.updatedAt.addingTimeInterval(2)
        )
        let recoveredFromDisk = JournalFirstInstallDraftRecord(
            generation: 7,
            date: date,
            title: "Recovered",
            body: "Imported from iCloud",
            updatedAt: olderOnDisk.updatedAt.addingTimeInterval(-1)
        )

        let merged = JournalFirstInstallDraftStore.merging(
            [olderOnDisk, recoveredFromDisk],
            into: [newerInMemory, createdAfterRead]
        )
        XCTAssertEqual(merged, [createdAfterRead, newerInMemory, recoveredFromDisk])

        var newestOnDisk = newerInMemory
        newestOnDisk.generation = 6
        XCTAssertEqual(
            JournalFirstInstallDraftStore.merging(
                [newestOnDisk],
                into: [newerInMemory]
            ),
            [newestOnDisk]
        )
    }

    func testOnlyNeverCommittedEmptyDraftsCountAsAbandoned() throws {
        var (record, version) = try committedVersionFixture(title: "", body: "")
        XCTAssertTrue(record.isAbandonedEmptyDraft)
        record.canonicalCommit = JournalFirstInstallDraftCanonicalCommit(
            storageID: version.locator.storageBasename,
            revision: version.revision
        )
        XCTAssertFalse(record.isAbandonedEmptyDraft)
        var withWriting = record
        withWriting.canonicalCommit = nil
        withWriting.body = " Something "
        XCTAssertFalse(withWriting.isAbandonedEmptyDraft)
        var withMedia = record
        withMedia.canonicalCommit = nil
        let ref = MediaRef(globalKey: "first-install:abandoned-media")
        withMedia.mediaRefs = [ref]
        XCTAssertFalse(withMedia.isAbandonedEmptyDraft)
    }

    private func committedVersionFixture(
        title: String,
        body: String
    ) throws -> (JournalFirstInstallDraftRecord, VersionedEntry) {
        let dateString = "2026-09-04"
        let date = try XCTUnwrap(DateFormatting.day(from: dateString))
        let entryID = EntryID()
        let locator = try StorageLocator.current(
            entryID: entryID,
            dateString: dateString
        )
        let digest = String(repeating: "c", count: 64)
        let revision = try Revision(
            entryID: entryID,
            locator: locator,
            persistedRevision: PersistedRevision(
                sequence: 1,
                writerID: "superseded-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
        let record = JournalFirstInstallDraftRecord(
            entryID: entryID,
            generation: 3,
            date: date,
            title: title,
            body: body
        )
        let version = VersionedEntry(
            id: entryID,
            entry: JournalEntry(
                date: date,
                body: body,
                sidecar: JournalSidecar(
                    date: dateString,
                    title: title,
                    logicalEntryID: entryID
                ),
                entryID: locator.storageBasename
            ),
            revision: revision,
            locator: locator
        )
        return (record, version)
    }

    private func revision(
        for version: VersionedEntry,
        sequence: UInt64,
        digestCharacter: Character
    ) throws -> Revision {
        let digest = String(repeating: digestCharacter, count: 64)
        return try Revision(
            entryID: version.id,
            locator: version.locator,
            persistedRevision: PersistedRevision(
                sequence: sequence,
                writerID: "superseded-test",
                operationID: UUID(),
                observedDigest: digest
            ),
            observedDigest: digest
        )
    }

    private func makeFixture() throws -> (root: URL, url: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "LocalJournal-FirstInstallDrafts-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        return (root, root.appendingPathComponent("drafts.json"))
    }
}
