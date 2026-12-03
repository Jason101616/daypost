import Foundation
import XCTest
@testable import LocalJournalCore

/// Issue #4: the sync indicator answers "would I lose anything if I deleted
/// the app now?" and must never reassure before iCloud confirms a copy.
final class JournalSafetyStatusTests: XCTestCase {
    private let confirmedAt = Date(timeIntervalSince1970: 1_790_000_000)

    private func inputs(
        usesICloud: Bool = true,
        account: Bool = true,
        attached: Bool = true,
        connecting: Bool = false,
        stalled: Bool = false,
        offline: Bool = false,
        drafts: Int = 0,
        pendingDrafts: Int = 0,
        attention: String? = nil,
        scan: JournalICloudUploadScan? = nil,
        unscannedWrites: Bool = false,
        uploadStalled: Bool = false,
        save: JournalOpenEntrySaveState = .settled
    ) -> JournalSafetyInputs {
        JournalSafetyInputs(
            usesICloud: usesICloud,
            hasICloudAccount: account,
            isICloudJournalAttached: attached,
            isConnecting: connecting,
            isConnectingStalled: stalled,
            isOffline: offline,
            unprotectedLocalDraftCount: drafts,
            pendingLocalDraftCount: pendingDrafts,
            attentionMessage: attention,
            uploadScan: scan,
            hasUnscannedLocalWrites: unscannedWrites,
            isUploadStalled: uploadStalled,
            openEntrySave: save,
            lastConfirmedProtectedAt: confirmedAt
        )
    }

    private func scan(
        pending: Int,
        error: String? = nil,
        pendingEntries: [String: Int] = [:]
    ) -> JournalICloudUploadScan {
        JournalICloudUploadScan(
            scannedAt: confirmedAt,
            ubiquitousFileCount: 10,
            pendingFileCount: pending,
            firstUploadError: error,
            pendingFilesByEntryStorageID: pendingEntries
        )
    }

    func testBuildWithoutICloudIsAlwaysLocalOnlyWithoutRetry() {
        let status = JournalSafetyEvaluator.evaluate(inputs(usesICloud: false, scan: scan(pending: 0)))
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .iCloudNotUsed)
        XCTAssertFalse(status.offersRetry)
    }

    func testFullyUploadedScanIsProtected() {
        let status = JournalSafetyEvaluator.evaluate(inputs(scan: scan(pending: 0)))
        XCTAssertEqual(status.level, .protected)
        XCTAssertEqual(status.reason, .allUploaded)
        XCTAssertEqual(status.lastConfirmedProtectedAt, confirmedAt)
    }

    func testPendingUploadsAreSyncing() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(scan: scan(pending: 3, pendingEntries: ["2026-09-19": 2]))
        )
        XCTAssertEqual(status.level, .syncing)
        // Counted in entries: one entry's .md and .json plus an index file.
        XCTAssertEqual(status.reason, .uploading(pendingEntryCount: 1))
    }

    func testMissingScanNeverClaimsProtection() {
        let status = JournalSafetyEvaluator.evaluate(inputs(scan: nil))
        XCTAssertEqual(status.level, .syncing)
        XCTAssertEqual(status.reason, .connecting)
    }

    func testUnavailableICloudIsLocalOnlyWithRetry() {
        let status = JournalSafetyEvaluator.evaluate(inputs(attached: false))
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .iCloudUnavailable)
        XCTAssertTrue(status.offersRetry)
    }

    func testConnectingIsSyncingEvenWithAStaleAttentionMessage() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(attached: false, connecting: true, attention: "Connecting to iCloud Drive")
        )
        XCTAssertEqual(status.level, .syncing)
        XCTAssertEqual(status.reason, .connecting)
    }

    func testConnectingIsReportedBeforeDraftsAreKnownToBeUnprotected() {
        // Every launch starts connecting; drafts cannot be judged until then.
        let status = JournalSafetyEvaluator.evaluate(inputs(attached: false, connecting: true, drafts: 2))
        XCTAssertEqual(status.level, .syncing)
        XCTAssertEqual(status.reason, .connecting)
        XCTAssertFalse(status.offersRetry)
    }

    func testUnprotectedLocalDraftsOutrankAnUploadedJournal() {
        let status = JournalSafetyEvaluator.evaluate(inputs(drafts: 2, scan: scan(pending: 0)))
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .unprotectedLocalDrafts(count: 2))
        XCTAssertTrue(status.offersRetry)
    }

    func testUploadErrorIsLocalOnlyEvenWhileOtherFilesUpload() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(scan: scan(pending: 4, error: "Not enough iCloud storage"))
        )
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .uploadFailed(message: "Not enough iCloud storage"))
    }

    func testAttentionMessageIsLocalOnly() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(attention: "Journal needs attention", scan: scan(pending: 0))
        )
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .needsAttention(message: "Journal needs attention"))
    }

    func testSummaryCountsOnlyUbiquitousFilesAndKeepsFirstError() {
        let states: [JournalICloudUploadScanner.FileUploadState] = [
            .init(isUbiquitous: true, isUploaded: true, uploadError: nil),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil),
            .init(isUbiquitous: true, isUploaded: false, uploadError: "Quota"),
            .init(isUbiquitous: false, isUploaded: false, uploadError: "ignored")
        ]
        let summary = JournalICloudUploadScanner.summarize(states, scannedAt: confirmedAt)
        XCTAssertEqual(summary.ubiquitousFileCount, 3)
        XCTAssertEqual(summary.pendingFileCount, 2)
        XCTAssertEqual(summary.firstUploadError, "Quota")
    }

    func testScanRestrictedToOneJournalCountsOnlyItsEntriesAndSharedFiles() {
        let states: [JournalICloudUploadScanner.FileUploadState] = [
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: "trip-a"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: "trip-a"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: "Quota", entryStorageID: "daily-b"),
            .init(isUbiquitous: true, isUploaded: true, uploadError: nil, entryStorageID: "trip-c"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: nil)
        ]
        let scan = JournalICloudUploadScanner.summarize(states, scannedAt: confirmedAt)
        XCTAssertEqual(scan.pendingFileCount, 4)

        let trip = scan.restricted(toEntryStorageIDs: ["trip-a", "trip-c"])
        XCTAssertEqual(trip.pendingFileCount, 3)
        XCTAssertNil(trip.firstUploadError)

        let daily = scan.restricted(toEntryStorageIDs: ["daily-b"])
        XCTAssertEqual(daily.pendingFileCount, 2)
        XCTAssertEqual(daily.firstUploadError, "Quota")
        XCTAssertEqual(JournalSafetyEvaluator.evaluate(inputs(scan: trip)).level, .syncing)
        XCTAssertEqual(JournalSafetyEvaluator.evaluate(inputs(scan: daily)).level, .localOnly)
    }

    func testScanOfLocalFolderFindsNoUbiquitousFiles() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("safety-scan-\(UUID().uuidString)", isDirectory: true)
        let month = root.appendingPathComponent("entries/2026/09", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("body".utf8).write(to: month.appendingPathComponent("2026-09-19.md"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("journals.json"))
        // Rebuilt-on-every-write caches say nothing about safety; the scan skips them.
        try Data("{}".utf8).write(to: root.appendingPathComponent("entries-index.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("timeline-catalog-v1.json"))

        let summary = JournalICloudUploadScanner.scan(root: root, now: confirmedAt)
        XCTAssertEqual(summary.ubiquitousFileCount, 0)
        XCTAssertEqual(summary.localFileCount, 2)
        XCTAssertEqual(summary.pendingFileCount, 0)
        XCTAssertNil(summary.firstUploadError)
        // Zero pending uploads is not evidence: none of these files is in iCloud.
        let status = JournalSafetyEvaluator.evaluate(inputs(scan: summary))
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .iCloudUnavailable)
    }

    func testEmptyJournalScanIsProtected() {
        // Nothing written yet means nothing to lose.
        let empty = JournalICloudUploadScan(
            scannedAt: confirmedAt,
            ubiquitousFileCount: 0,
            pendingFileCount: 0,
            firstUploadError: nil
        )
        XCTAssertEqual(JournalSafetyEvaluator.evaluate(inputs(scan: empty)).level, .protected)
    }

    func testSignedOutIsNamedAheadOfConnectingAndAttention() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(account: false, attached: false, connecting: true, drafts: 2, attention: "Connecting to iCloud Drive")
        )
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .iCloudUnavailable)
        XCTAssertTrue(status.offersRetry)
    }

    func testUploadErrorOutranksConnecting() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(connecting: true, scan: scan(pending: 2, error: "Not enough iCloud storage"))
        )
        XCTAssertEqual(status.reason, .uploadFailed(message: "Not enough iCloud storage"))
    }

    func testStalledConnectingLetsRisksSurfaceAndOffersRetry() {
        let drafts = JournalSafetyEvaluator.evaluate(inputs(connecting: true, stalled: true, drafts: 1))
        XCTAssertEqual(drafts.reason, .unprotectedLocalDrafts(count: 1))

        let blocked = JournalSafetyEvaluator.evaluate(
            inputs(connecting: true, stalled: true, attention: "Writer blocked")
        )
        XCTAssertEqual(blocked.reason, .needsAttention(message: "Writer blocked"))

        let slow = JournalSafetyEvaluator.evaluate(inputs(connecting: true, stalled: true))
        XCTAssertEqual(slow.level, .syncing)
        XCTAssertEqual(slow.reason, .connectionSlow)
        XCTAssertTrue(slow.offersRetry)
    }

    func testOfflineExplainsUnfinishedWorkButKeepsAnUploadedJournalProtected() {
        let pending = JournalSafetyEvaluator.evaluate(
            inputs(offline: true, scan: scan(pending: 2, error: "The Internet connection appears to be offline."))
        )
        XCTAssertEqual(pending.level, .localOnly)
        XCTAssertEqual(pending.reason, .offline)
        XCTAssertEqual(
            JournalSafetyEvaluator.evaluate(inputs(offline: true, drafts: 1)).reason,
            .offline
        )
        let uploaded = JournalSafetyEvaluator.evaluate(inputs(offline: true, scan: scan(pending: 0)))
        XCTAssertEqual(uploaded.level, .protected)
    }

    func testWritesNewerThanTheScanAreNeverProtected() {
        let status = JournalSafetyEvaluator.evaluate(inputs(scan: scan(pending: 0), unscannedWrites: true))
        XCTAssertEqual(status.level, .syncing)
        XCTAssertEqual(status.reason, .uploading(pendingEntryCount: 0))
    }

    func testNewerEditsOfABackedUpDraftAreSyncingNotLocalOnly() {
        // Typing into a draft whose earlier version is in iCloud must not
        // flash "would be lost" between recovery-copy passes.
        let status = JournalSafetyEvaluator.evaluate(inputs(pendingDrafts: 1, scan: scan(pending: 0)))
        XCTAssertEqual(status.level, .syncing)
        XCTAssertEqual(status.reason, .uploading(pendingEntryCount: 1))
    }

    func testUploadsPendingPastTheStallLimitAskForAction() {
        let status = JournalSafetyEvaluator.evaluate(
            inputs(scan: scan(pending: 2, pendingEntries: ["a": 1, "b": 1]), uploadStalled: true)
        )
        XCTAssertEqual(status.level, .localOnly)
        XCTAssertEqual(status.reason, .uploadStalled(pendingEntryCount: 2))
        XCTAssertTrue(status.offersRetry)
    }

    func testOpenEntrySaveStateOutranksJournalWideAnswer() {
        let failed = JournalSafetyEvaluator.evaluate(inputs(scan: scan(pending: 0), save: .failed))
        XCTAssertEqual(failed.level, .localOnly)
        XCTAssertEqual(failed.reason, .entryNotSaved)
        XCTAssertEqual(
            JournalSafetyEvaluator.evaluate(inputs(usesICloud: false, save: .failed)).reason,
            .entryNotSaved
        )

        let saving = JournalSafetyEvaluator.evaluate(inputs(scan: scan(pending: 0), save: .saving))
        XCTAssertEqual(saving.level, .syncing)
        XCTAssertEqual(saving.reason, .uploading(pendingEntryCount: 1))
    }

    func testOneEntryIgnoresSharedFilesCatchingUpElsewhere() {
        let states: [JournalICloudUploadScanner.FileUploadState] = [
            .init(isUbiquitous: true, isUploaded: true, uploadError: nil, entryStorageID: "open"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: "other"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: "Quota", entryStorageID: nil)
        ]
        let scan = JournalICloudUploadScanner.summarize(states, scannedAt: confirmedAt)
        let entryOnly = scan.restricted(toEntryStorageIDs: ["open"], includingSharedFiles: false)
        XCTAssertEqual(entryOnly.pendingFileCount, 0)
        XCTAssertNil(entryOnly.firstUploadError)
        XCTAssertEqual(JournalSafetyEvaluator.evaluate(inputs(scan: entryOnly)).level, .protected)
        XCTAssertEqual(scan.restricted(toEntryStorageIDs: ["open"]).firstUploadError, "Quota")
    }

    // MARK: Writer hysteresis

    private func at(_ seconds: TimeInterval) -> Date {
        confirmedAt.addingTimeInterval(seconds)
    }

    func testRevokedWriterKeepsItsAnswerBrieflyThenReports() {
        // A promotion swaps the writer: Backed up must not flash orange.
        var hold = JournalWriterSafetyHold()
        hold.writerAvailabilityChanged(isWritable: false, wasWritable: true, isPreparing: false, now: at(0))
        XCTAssertTrue(hold.isSettling(isWritable: false, now: at(5)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(5)))
        XCTAssertFalse(hold.isSettling(isWritable: false, now: at(9)))
        XCTAssertFalse(hold.isSettling(isWritable: true, now: at(5)))

        hold.writerAvailabilityChanged(isWritable: true, wasWritable: false, isPreparing: false, now: at(6))
        XCTAssertNil(hold.unavailableSince)
        XCTAssertNil(hold.settleDeadline)
        XCTAssertTrue(hold.deadlines.isEmpty)
    }

    func testLaunchReadsAsConnectingUntilTheFirstPreparationEnds() {
        // Launch has no writer yet: before and during the first setup pass
        // that is "Syncing", not "Not backed up" (bounded).
        var hold = JournalWriterSafetyHold()
        hold.observe(isWritable: false, isLoading: false, now: at(0))
        XCTAssertTrue(hold.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(30)))
        XCTAssertTrue(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(90)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(121)))

        // The first pass ended without a writer: the usual short hold, then
        // the real answer.
        var failed = JournalWriterSafetyHold()
        failed.observe(isWritable: false, isLoading: false, now: at(0))
        failed.preparationChanged(isPreparing: true, isWritable: false, isLoading: false, now: at(1))
        failed.preparationChanged(isPreparing: false, isWritable: false, isLoading: false, now: at(20))
        XCTAssertTrue(failed.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(25)))
        XCTAssertFalse(failed.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(29)))
    }

    func testPreparationStretchesARevokedWritersHoldUpToTheLimit() {
        var hold = JournalWriterSafetyHold()
        hold.writerAvailabilityChanged(isWritable: false, wasWritable: true, isPreparing: true, now: at(0))
        XCTAssertTrue(hold.isSettling(isWritable: false, now: at(50)))
        hold.preparationChanged(isPreparing: false, isWritable: false, isLoading: false, now: at(20))
        XCTAssertTrue(hold.isSettling(isWritable: false, now: at(27)))
        XCTAssertFalse(hold.isSettling(isWritable: false, now: at(29)))

        var long = JournalWriterSafetyHold()
        long.writerAvailabilityChanged(isWritable: false, wasWritable: true, isPreparing: false, now: at(0))
        long.preparationChanged(isPreparing: true, isWritable: false, isLoading: false, now: at(5))
        XCTAssertTrue(long.isSettling(isWritable: false, now: at(59)))
        XCTAssertFalse(long.isSettling(isWritable: false, now: at(61)))
    }

    func testRetryAfterTheHoldRanOutNeverFlashesBackedUpOrSyncing() {
        var hold = JournalWriterSafetyHold()
        hold.writerAvailabilityChanged(isWritable: false, wasWritable: true, isPreparing: false, now: at(0))
        hold.preparationChanged(isPreparing: true, isWritable: false, isLoading: false, now: at(30))
        XCTAssertFalse(hold.isSettling(isWritable: false, now: at(31)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(31)))
        hold.preparationChanged(isPreparing: false, isWritable: false, isLoading: false, now: at(32))
        XCTAssertFalse(hold.isSettling(isWritable: false, now: at(33)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(33)))
    }

    func testGapsBetweenLaunchPreparationPassesStillReadAsConnecting() {
        var hold = JournalWriterSafetyHold()
        hold.observe(isWritable: false, isLoading: false, now: at(0))
        hold.preparationChanged(isPreparing: true, isWritable: false, isLoading: false, now: at(1))
        XCTAssertTrue(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(2)))
        hold.preparationChanged(isPreparing: false, isWritable: false, isLoading: false, now: at(5))
        XCTAssertTrue(hold.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(10)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: false, now: at(14)))
        // However often preparation retries, a writer missing past the
        // limit is reported.
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(61)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: true, isUpdating: true, now: at(2)))
    }

    func testLoadingDoesNotUseUpTheWritersWindow() {
        var hold = JournalWriterSafetyHold()
        hold.observe(isWritable: false, isLoading: true, now: at(0))
        hold.observe(isWritable: false, isLoading: true, now: at(50))
        hold.observe(isWritable: false, isLoading: false, now: at(70))
        XCTAssertEqual(hold.unavailableSince, at(50))
        // Before the first preparation ends, the launch limit applies.
        XCTAssertTrue(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(169)))
        XCTAssertFalse(hold.isPreparing(isWriterAvailable: false, isUpdating: true, now: at(171)))

        hold.observe(isWritable: true, isLoading: false, now: at(112))
        XCTAssertNil(hold.unavailableSince)
    }

    func testPendingEntryCountCountsEntriesNotFiles() {
        let states: [JournalICloudUploadScanner.FileUploadState] = [
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: "trip-a"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: "trip-a"),
            .init(isUbiquitous: true, isUploaded: false, uploadError: nil, entryStorageID: nil)
        ]
        let summary = JournalICloudUploadScanner.summarize(states, scannedAt: confirmedAt)
        XCTAssertEqual(summary.pendingFileCount, 3)
        XCTAssertEqual(summary.pendingEntryCount, 1)
    }
}

final class JournalEntryUploadStateTests: XCTestCase {
    private func scan(
        ubiquitous: Int = 4,
        local: Int = 0,
        pending: [String: Int] = [:],
        errors: [String: String] = [:]
    ) -> JournalICloudUploadScan {
        JournalICloudUploadScan(
            scannedAt: Date(timeIntervalSince1970: 100),
            ubiquitousFileCount: ubiquitous,
            localFileCount: local,
            pendingFileCount: pending.values.reduce(0, +),
            firstUploadError: errors.values.first,
            pendingFilesByEntryStorageID: pending,
            uploadErrorsByEntryStorageID: errors
        )
    }

    private func resolve(
        _ id: String = "e1",
        inICloud: Bool = true,
        scan: JournalICloudUploadScan?,
        written: Bool = false,
        offline: Bool = false
    ) -> JournalEntryUploadState {
        .resolve(
            storageID: id,
            isJournalInICloud: inICloud,
            scan: scan,
            hasLocalWriteSinceScan: written,
            isNetworkOffline: offline
        )
    }

    func testUnreachableJournalIsOrangeNeverBlank() {
        XCTAssertEqual(resolve(inICloud: false, scan: scan()), .onlyOnThisDevice)
    }

    func testMissingScanIsUploadingNeverProtected() {
        XCTAssertEqual(resolve(scan: nil), .uploading)
    }

    func testFullyUploadedEntryIsInICloud() {
        XCTAssertEqual(resolve(scan: scan()), .inICloud)
    }

    func testOnlyThisEntrysPendingFileMakesItUploading() {
        let s = scan(pending: ["e1": 2])
        XCTAssertEqual(resolve("e1", scan: s), .uploading)
        XCTAssertEqual(resolve("e2", scan: s), .inICloud)
    }

    func testWriteSinceScanIsUploadingUntilTheNextScan() {
        XCTAssertEqual(resolve(scan: scan(), written: true), .uploading)
    }

    func testOfflineTurnsPendingWorkIntoOnlyOnThisDevice() {
        XCTAssertEqual(
            resolve(scan: scan(pending: ["e1": 1]), offline: true),
            .onlyOnThisDevice
        )
        XCTAssertEqual(
            resolve(scan: scan(), written: true, offline: true),
            .onlyOnThisDevice
        )
        XCTAssertEqual(resolve(scan: scan(), offline: true), .inICloud)
    }

    func testUploadErrorForThisEntryIsOnlyOnThisDevice() {
        let s = scan(errors: ["e1": "quota"])
        XCTAssertEqual(resolve("e1", scan: s), .onlyOnThisDevice)
        XCTAssertEqual(resolve("e2", scan: s), .inICloud)
    }

    func testFolderICloudDoesNotTrackIsOnlyOnThisDevice() {
        XCTAssertEqual(
            resolve(scan: scan(ubiquitous: 0, local: 3)),
            .onlyOnThisDevice
        )
    }
}
