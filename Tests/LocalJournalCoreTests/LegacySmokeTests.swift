import Foundation
import XCTest
@testable import LocalJournalCore

private func expect(
    _ condition: @autoclosure () -> Bool,
    _ message: String,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertTrue(condition(), message, file: file, line: line)
}

final class LegacySmokeTests: XCTestCase {
    func testLegacySmokeSuite() throws {

let root = FileManager.default.temporaryDirectory
    .appendingPathComponent("LocalJournalSmoke-\(UUID().uuidString)", isDirectory: true)
defer { try? FileManager.default.removeItem(at: root) }

let store = JournalStore(rootURL: root)
let date = DateFormatting.day(from: "2026-06-18")!
var entry = JournalEntry(date: date)
entry.sidecar.title = "Aurora Arrival"
entry.body = "# Aurora\n\nHarbour day."
let ref = MediaRef(
    cloudIdentifier: "cloud-a",
    localIdentifier: "local-a",
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_0001.HEIC"
)
entry.sidecar.mediaRefs = [ref]
try store.save(entry)

let added = try store.addMediaToEntry(ref, for: date)
expect(added.sidecar.pinnedMedia.count == 1, "add media to entry failed")
let enrichedRef = MediaRef(
    cloudIdentifier: "cloud-a",
    localIdentifier: "local-a-new",
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_0001.HEIC",
    pixelWidth: 4032,
    pixelHeight: 3024,
    latitude: 10.5000,
    longitude: -29.9000
)
let merged = try store.upsertMediaRefs([enrichedRef], for: date)
expect(merged.sidecar.mediaRefs.count == 1, "same media should merge instead of duplicate")
expect(merged.sidecar.mediaRefs.first?.localIdentifier == "local-a-new", "merged media should refresh local identifier")
expect(merged.sidecar.mediaRefs.first?.latitude == 10.5000, "merged media should refresh latitude")
expect(merged.sidecar.mediaRefs.first?.longitude == -29.9000, "merged media should refresh longitude")
expect(merged.sidecar.mediaRefs.first?.locationClusterKey == "10.50,-29.90", "location cluster key should be stable")
expect(merged.sidecar.pinnedMedia.first?.localIdentifier == "local-a-new", "entry media should refresh with canonical ref")
expect(merged.sidecar.pinnedMedia.first?.latitude == 10.5000, "entry media should refresh latitude")
let localAvailability = MediaAvailabilityResult(status: .localOriginal, progress: 1)
let localAvailableEntry = try store.updateMediaAvailability(enrichedRef, result: localAvailability, for: date)
expect(localAvailableEntry.sidecar.mediaRefs.first?.resolvedAvailabilityStatus == .localOriginal, "availability update should persist local original status")
expect(localAvailableEntry.sidecar.pinnedMedia.first?.resolvedAvailabilityStatus == .localOriginal, "availability update should sync entry media refs")
let cloudOnlyRefresh = enrichedRef.withAvailability(MediaAvailabilityResult(status: .iCloud))
let availabilityMerged = try store.upsertMediaRefs([cloudOnlyRefresh], for: date)
expect(availabilityMerged.sidecar.mediaRefs.first?.resolvedAvailabilityStatus == .localOriginal, "media refresh should not downgrade local original status to iCloud")
let removed = try store.removeMediaFromEntry(ref, for: date)
expect(removed.sidecar.pinnedMedia.isEmpty, "remove should clear shown entry media")
expect(removed.sidecar.hiddenMedia.count == 1, "remove media from entry failed")
expect(removed.sidecar.hiddenMedia.first?.resolvedAvailabilityStatus == .localOriginal, "remove should preserve availability status")
let localOnlyRef = MediaRef(
    localIdentifier: "local-refresh-old",
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_REFRESH.HEIC",
    pixelWidth: 4032,
    pixelHeight: 3024
)
let localOnlyRefRefreshed = MediaRef(
    localIdentifier: "local-refresh-new",
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_REFRESH.HEIC",
    pixelWidth: 4032,
    pixelHeight: 3024
)
var hiddenIdentityEntry = JournalEntry(date: date)
hiddenIdentityEntry.sidecar.mediaRefs = [localOnlyRefRefreshed]
hiddenIdentityEntry.sidecar.hiddenMedia = [localOnlyRef]
expect(hiddenIdentityEntry.isHidden(localOnlyRefRefreshed), "Removed media should match refreshed PhotoKit identifiers")
expect(hiddenIdentityEntry.visibleMediaRefs.isEmpty, "entry preview media should exclude Removed media after identifier refresh")
var duplicateIdentityEntry = JournalEntry(date: date)
duplicateIdentityEntry.sidecar.pinnedMedia = [localOnlyRef]
duplicateIdentityEntry.sidecar.mediaRefs = [localOnlyRefRefreshed]
expect(duplicateIdentityEntry.visibleMediaRefs.count == 1, "entry preview media should dedupe refreshed same-media refs")
let localOnlyAdded = try store.upsertMediaRefs([localOnlyRef], for: date)
expect(localOnlyAdded.sidecar.mediaRefs.contains { $0.representsSameMedia(as: localOnlyRef) }, "local-only media setup failed")
let localOnlyRemoved = try store.removeMediaFromEntry(localOnlyRef, for: date)
expect(localOnlyRemoved.sidecar.hiddenMedia.contains { $0.representsSameMedia(as: localOnlyRefRefreshed) }, "remove should preserve identity across local id refresh")
let localOnlyRestored = try store.restoreMediaToEntry(localOnlyRefRefreshed, for: date)
expect(!localOnlyRestored.sidecar.hiddenMedia.contains { $0.representsSameMedia(as: localOnlyRef) }, "restore should clear Removed using refreshed identity")
let secondRef = MediaRef(
    cloudIdentifier: "cloud-b",
    localIdentifier: "local-b",
    creationDate: date,
    mediaType: .video,
    duration: 12,
    filename: "IMG_0002.MOV"
)
let batchAdded = try store.addMediaToEntry([ref, secondRef], for: date)
expect(batchAdded.sidecar.pinnedMedia.count == 2, "batch add media to entry failed")
expect(batchAdded.sidecar.hiddenMedia.isEmpty, "batch add should restore removed media")
let batchRemovedLinkedRefs = try store.removeLinkedMediaRefs([secondRef], for: date)
expect(batchRemovedLinkedRefs.sidecar.pinnedMedia.count == 1, "batch broken-ref cleanup should remove only selected media")
expect(batchRemovedLinkedRefs.sidecar.pinnedMedia.first?.stableKey == ref.stableKey, "batch broken-ref cleanup removed the wrong media")
let readded = try store.addMediaToEntry([secondRef], for: date)
expect(readded.sidecar.pinnedMedia.count == 2, "re-add after broken-ref cleanup failed")
let batchRemoved = try store.removeMediaFromEntry([ref, secondRef], for: date)
expect(batchRemoved.sidecar.pinnedMedia.isEmpty, "batch remove should clear shown entry media")
expect(batchRemoved.sidecar.hiddenMedia.count == 2, "batch remove failed")
let batchRestored = try store.restoreMediaToEntry([ref], for: date)
expect(batchRestored.sidecar.hiddenMedia.count == 1, "batch restore should remove only selected media from Removed")
let restoredMissingRef = try store.restoreMediaToEntry([secondRef], for: date)
expect(restoredMissingRef.sidecar.hiddenMedia.isEmpty, "restore should clear remaining Removed media")
expect(
    restoredMissingRef.sidecar.mediaRefs.contains { $0.representsSameMedia(as: secondRef) },
    "restore should make a Removed-only media ref visible in entry media"
)

let manyPreviewRefs = (0..<500).map { index in
    MediaRef(
        cloudIdentifier: "preview-\(index)",
        creationDate: date.addingTimeInterval(Double(index)),
        mediaType: .photo,
        filename: index.isMultiple(of: 7) ? "IMG_\(index).PNG" : "IMG_\(index).HEIC",
        pixelWidth: index.isMultiple(of: 7) ? 1320 : 4032,
        pixelHeight: index.isMultiple(of: 7) ? 2868 : 3024,
        latitude: index.isMultiple(of: 3) ? 10.5000 : nil,
        longitude: index.isMultiple(of: 3) ? -29.9000 : nil
    )
}
let previewSelection = MediaPreviewSelector.previewRefs(from: manyPreviewRefs, maxCount: 4)
expect(previewSelection.count == 4, "preview selector should cap representative refs")
expect(!previewSelection.contains { ($0.filename ?? "").hasSuffix(".PNG") }, "preview selector should avoid screenshots when enough photos exist")

let loaded = try store.loadEntry(for: date)
expect(loaded.body.contains("Harbour"), "markdown round-trip failed")
expect(loaded.sidecar.title == "Aurora Arrival", "explicit title round-trip failed")
expect(!loaded.sidecar.isStarred, "new entries should not be starred by default")
expect(loaded.title == "Aurora Arrival", "entry title should prefer explicit sidecar title")
expect(loaded.excerpt == "Harbour day.", "entry excerpt should skip headings")
expect(loaded.exportMarkdown.hasPrefix("# Aurora Arrival\n\n# Aurora"), "export should include explicit title heading")
expect(store.markdownURL(for: date).path.hasSuffix("entries/2026/06/2026-06-18.md"), "markdown URL shape changed")
expect(store.sidecarURL(for: date).path.hasSuffix("entries/2026/06/2026-06-18.json"), "sidecar URL shape changed")
let starredEntry = try store.setStarred(true, for: date)
expect(starredEntry.sidecar.isStarred, "setStarred should mark the entry")
let unstarredEntry = try store.setStarred(false, for: date)
expect(!unstarredEntry.sidecar.isStarred, "setStarred should clear the entry mark")
let sidecarOnlyDate = DateFormatting.day(from: "2026-06-10")!
var sidecarOnlyBaseEntry = JournalEntry(date: sidecarOnlyDate)
sidecarOnlyBaseEntry.sidecar.title = "Sidecar Race"
sidecarOnlyBaseEntry.body = "Original sidecar race body"
try store.save(sidecarOnlyBaseEntry)
let sidecarOnlyBaseLoaded = try store.loadEntry(for: sidecarOnlyDate)
var autosaveTextEntry = try store.loadEntry(id: sidecarOnlyBaseLoaded.id)
autosaveTextEntry.body = "Typed autosave text should survive media writes."
try store.save(autosaveTextEntry)
let markdownSnapshotBeforeSidecarOnly = store.fileSnapshot(forEntryID: sidecarOnlyBaseLoaded.id)
Thread.sleep(forTimeInterval: 1.05)
let sidecarOnlyRef = MediaRef(
    cloudIdentifier: "cloud-sidecar-only",
    localIdentifier: "local-sidecar-only",
    creationDate: sidecarOnlyDate,
    mediaType: .photo,
    filename: "IMG_SIDECAR_ONLY.HEIC"
)
let sidecarOnlyEntry = try store.addMediaToEntry(sidecarOnlyRef, forEntryID: sidecarOnlyBaseLoaded.id)
let markdownSnapshotAfterSidecarOnly = store.fileSnapshot(forEntryID: sidecarOnlyBaseLoaded.id)
expect(sidecarOnlyEntry.body.contains("Typed autosave text"), "sidecar-only media update should return the latest markdown body")
expect(markdownSnapshotAfterSidecarOnly.markdownModificationDate == markdownSnapshotBeforeSidecarOnly.markdownModificationDate, "sidecar-only media update should not rewrite markdown")
expect(markdownSnapshotAfterSidecarOnly.markdownContentDigest == markdownSnapshotBeforeSidecarOnly.markdownContentDigest, "sidecar-only media update should not alter markdown content")
Thread.sleep(forTimeInterval: 1.05)
let sidecarAvailabilityEntry = try store.updateMediaAvailability(
    sidecarOnlyRef,
    result: MediaAvailabilityResult(status: .localOriginal, progress: 1),
    forEntryID: sidecarOnlyBaseLoaded.id
)
let markdownSnapshotAfterAvailability = store.fileSnapshot(forEntryID: sidecarOnlyBaseLoaded.id)
expect(sidecarAvailabilityEntry.body.contains("Typed autosave text"), "availability update should preserve the latest markdown body")
expect(markdownSnapshotAfterAvailability.markdownModificationDate == markdownSnapshotBeforeSidecarOnly.markdownModificationDate, "availability update should not rewrite markdown")
let entryBeforeMove = try store.addMediaToEntry([ref, secondRef], for: date)
expect(entryBeforeMove.sidecar.pinnedMedia.count == 2, "moveEntry setup should have entry media")

let movedDate = DateFormatting.day(from: "2026-06-21")!
let movedEntry = try store.moveEntry(from: date, to: movedDate)
expect(movedEntry.dateString == "2026-06-21", "moveEntry should update the entry date")
expect(movedEntry.body.contains("Harbour"), "moveEntry should preserve markdown body")
expect(movedEntry.sidecar.title == "Aurora Arrival", "moveEntry should preserve title")
expect(movedEntry.sidecar.pinnedMedia.count == 2, "moveEntry should preserve entry media")
expect(!FileManager.default.fileExists(atPath: store.markdownURL(for: date).path), "moveEntry should remove source markdown")
expect(FileManager.default.fileExists(atPath: store.markdownURL(for: movedDate).path), "moveEntry should create target markdown")
let loadedMovedEntries = try store.loadEntries()
expect(loadedMovedEntries.contains { $0.dateString == "2026-06-21" }, "moved entry should appear in entries index")
expect(!loadedMovedEntries.contains { $0.dateString == "2026-06-18" }, "source entry should leave entries index after move")

var targetConflict = JournalEntry(date: DateFormatting.day(from: "2026-06-22")!)
targetConflict.body = "Existing target"
try store.save(targetConflict)
let movedIntoExistingDay = try store.moveEntry(from: movedDate, to: targetConflict.date)
expect(movedIntoExistingDay.dateString == "2026-06-22", "moveEntry should allow multiple entries on one day")
expect(movedIntoExistingDay.body.contains("Harbour"), "moveEntry should preserve source body when target day has another entry")
let sameDayAfterMove = try store.loadEntries().filter { $0.dateString == "2026-06-22" }
expect(sameDayAfterMove.count == 2, "moveEntry should create a second entry instead of overwriting the target day")
expect(sameDayAfterMove.contains { $0.body == "Existing target" }, "moveEntry should keep the existing target entry")
expect(sameDayAfterMove.contains { $0.body.contains("Harbour") }, "moveEntry should keep the moved entry body")

let stableSameDayDate = DateFormatting.day(from: "2026-06-16")!
var stableBaseEntry = JournalEntry(date: stableSameDayDate)
stableBaseEntry.body = "Base same-day entry"
try store.save(stableBaseEntry)
let stableSecondEntry = try store.createEntry(
    on: stableSameDayDate,
    body: "Second same-day entry"
)
let sidecarDecoder = JSONDecoder()
sidecarDecoder.dateDecodingStrategy = .iso8601
let sidecarEncoder = JSONEncoder()
sidecarEncoder.dateEncodingStrategy = .iso8601
sidecarEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
let stableBaseSidecarURL = store.sidecarURL(forEntryID: stableBaseEntry.id)
var stableBaseSidecar = try sidecarDecoder.decode(
    JournalSidecar.self,
    from: Data(contentsOf: stableBaseSidecarURL)
)
stableBaseSidecar.updatedAt = Date(timeIntervalSince1970: 4_102_444_800)
try sidecarEncoder.encode(stableBaseSidecar).write(to: stableBaseSidecarURL, options: .atomic)
let stableSameDayEntries = try store.loadEntries().filter { $0.dateString == "2026-06-16" }
expect(stableSameDayEntries.map(\.id) == [stableSecondEntry.id, stableBaseEntry.id], "same-day entry ordering should be stable and ignore updatedAt")

let trashRoundTripDate = DateFormatting.day(from: "2026-06-24")!
var trashRoundTripEntry = JournalEntry(date: trashRoundTripDate)
trashRoundTripEntry.sidecar.title = "Trash Round Trip"
trashRoundTripEntry.body = "Recoverable body"
try store.save(trashRoundTripEntry)
let trashedRoundTripEntry = try store.moveToTrash(date: trashRoundTripDate)
expect(trashedRoundTripEntry.sidecar.isTrashed, "moveToTrash should mark the entry as trashed")
let activeAfterTrash = try store.loadEntries()
let trashAfterTrash = try store.loadTrashEntries()
expect(!activeAfterTrash.contains { $0.dateString == "2026-06-24" }, "trashed entry should leave active entries")
expect(trashAfterTrash.contains { $0.dateString == "2026-06-24" }, "trashed entry should appear in Trash")
let newEntryWhileOldIsTrashed = try store.createEntry(on: trashRoundTripDate, title: "New Same Day")
expect(!newEntryWhileOldIsTrashed.sidecar.isTrashed, "new entry should be active even when same-day entry is in Trash")
expect(newEntryWhileOldIsTrashed.id != trashedRoundTripEntry.id, "new entry should not reuse the trashed entry id")
let activeAfterSameDayCreate = try store.loadEntries()
let trashAfterSameDayCreate = try store.loadTrashEntries()
expect(activeAfterSameDayCreate.filter { $0.dateString == "2026-06-24" }.count == 1, "same-day new entry should appear in active entries")
expect(trashAfterSameDayCreate.filter { $0.dateString == "2026-06-24" }.count == 1, "same-day trashed entry should remain in Trash")
let restoredRoundTripEntry = try store.restoreFromTrash(id: trashedRoundTripEntry.id)
expect(!restoredRoundTripEntry.sidecar.isTrashed, "restoreFromTrash should clear the trash marker")
let activeAfterRestore = try store.loadEntries()
let trashAfterRestore = try store.loadTrashEntries()
expect(activeAfterRestore.filter { $0.dateString == "2026-06-24" }.count == 2, "restored entry should return alongside the same-day new entry")
expect(!trashAfterRestore.contains { $0.dateString == "2026-06-24" }, "restored entry should leave Trash")

let batchTrashDate = DateFormatting.day(from: "2026-06-15")!
var batchTrashBase = JournalEntry(date: batchTrashDate)
batchTrashBase.body = "Batch trash base"
try store.save(batchTrashBase)
let batchTrashSecond = try store.createEntry(on: batchTrashDate, body: "Batch trash second")
let batchTrashedEntries = try store.moveToTrash(ids: [batchTrashBase.id, batchTrashSecond.id])
expect(batchTrashedEntries.count == 2, "batch moveToTrash should process all selected entries")
let batchActiveEntries = try store.loadEntries().filter { $0.dateString == "2026-06-15" }
let batchTrashEntries = try store.loadTrashEntries().filter { $0.dateString == "2026-06-15" }
expect(batchActiveEntries.isEmpty, "batch moveToTrash should remove all selected entries from active list")
expect(batchTrashEntries.count == 2, "batch moveToTrash should put every selected entry in Trash")

var fallbackEntry = JournalEntry(date: DateFormatting.day(from: "2026-06-19")!)
fallbackEntry.body = "Fallback title\n\nBody."
try store.save(fallbackEntry)
try #"{"date":"2026-06-19","title":"","pinnedMedia":[],"hiddenMedia":[],"mediaRefs":[]}"#
    .write(to: store.sidecarURL(for: fallbackEntry.date), atomically: true, encoding: .utf8)
let fallbackLoaded = try store.loadEntry(for: fallbackEntry.date)
expect(fallbackLoaded.sidecar.title.isEmpty, "empty explicit title should remain empty")
expect(!fallbackLoaded.sidecar.isStarred, "old sidecars without isStarred should decode as false")
expect(fallbackLoaded.title == "Fallback title", "entry title should fall back to first body line")
expect(fallbackLoaded.displayTitle == "Fallback title", "display title should use a real body title")
expect(fallbackLoaded.excerpt == "Body.", "entry excerpt should skip fallback title")
expect(fallbackLoaded.exportMarkdown == fallbackLoaded.body, "export should not add a duplicate fallback title")

var datePlaceholderEntry = JournalEntry(date: DateFormatting.day(from: "2026-06-23")!)
datePlaceholderEntry.body = "# 2026-06-23\n\nBody after date heading."
expect(datePlaceholderEntry.title == "2026-06-23", "legacy title should still fall back to date heading")
expect(datePlaceholderEntry.displayTitle == nil, "display title should suppress date placeholder headings")
expect(datePlaceholderEntry.excerpt == "Body after date heading.", "excerpt should remain visible without a date placeholder title")

let extractedTags = JournalEntry.extractTags(
    from: "# Not a tag heading\nAurora notes with #Aurora, #family-trip and #food_ideas.\nRepeat #aurora."
)
expect(extractedTags == ["aurora", "family-trip", "food_ideas"], "tag extraction should skip headings, normalize case, and deduplicate")

let conflictDate = DateFormatting.day(from: "2026-06-20")!
var conflictEntry = JournalEntry(date: conflictDate)
conflictEntry.sidecar.title = "Conflict Draft"
conflictEntry.body = "Original body"
try store.save(conflictEntry)
let initialSnapshot = store.fileSnapshot(for: conflictDate)
try "Original body".write(to: store.markdownURL(for: conflictDate), atomically: true, encoding: .utf8)
let sameContentSnapshot = store.fileSnapshot(for: conflictDate)
expect(!sameContentSnapshot.hasDifferentMarkdown(from: initialSnapshot), "same markdown content should not trigger a conflict")
try "External edit that arrived from sync\n".write(to: store.markdownURL(for: conflictDate), atomically: true, encoding: .utf8)
let changedSnapshot = store.fileSnapshot(for: conflictDate)
expect(changedSnapshot.hasDifferentMarkdown(from: initialSnapshot), "external markdown edits should change the file snapshot")
conflictEntry.body = "Local unsaved draft"
let conflictURL = try store.saveConflictCopy(conflictEntry)
expect(conflictURL.lastPathComponent.contains("conflict"), "conflict copy should be named clearly")
let conflictCopyBody = try String(contentsOf: conflictURL, encoding: .utf8)
expect(conflictCopyBody.contains("Local unsaved draft"), "conflict copy should preserve the local draft")
let canonicalBody = try String(contentsOf: store.markdownURL(for: conflictDate), encoding: .utf8)
expect(canonicalBody.contains("External edit"), "conflict copy should not overwrite the canonical markdown file")

let emptyConflictDate = DateFormatting.day(from: "2026-06-18")!
let missingMarkdownSnapshot = store.fileSnapshot(for: emptyConflictDate)
try FileManager.default.createDirectory(
    at: store.markdownURL(for: emptyConflictDate).deletingLastPathComponent(),
    withIntermediateDirectories: true
)
try Data().write(to: store.markdownURL(for: emptyConflictDate), options: .atomic)
let emptyMarkdownSnapshot = store.fileSnapshot(for: emptyConflictDate)
expect(!emptyMarkdownSnapshot.hasDifferentMarkdown(from: missingMarkdownSnapshot), "missing and empty markdown should not trigger a conflict")

var olderEntry = JournalEntry(date: DateFormatting.day(from: "2026-06-17")!)
olderEntry.body = "Older saved day"
try store.save(olderEntry)
let loadedEntries = try store.loadEntries()
let loadedEntryDates = Array(loadedEntries.map(\.dateString).prefix(3))
expect(loadedEntryDates == ["2026-06-24", "2026-06-24", "2026-06-22"], "entries should sort newest first and keep same-day duplicates")
expect(loadedEntries.filter { $0.dateString == "2026-06-20" }.count == 1, "conflict copies should not create duplicate day entries")
let sameDayConflictEntry = try store.createEntry(on: conflictDate, title: "Second Conflict", body: "Canonical second")
var sameDayConflictDraft = sameDayConflictEntry
sameDayConflictDraft.body = "Unsaved second draft"
let sameDayConflictURL = try store.saveConflictCopy(sameDayConflictDraft)
expect(
    sameDayConflictURL.lastPathComponent.hasPrefix("\(sameDayConflictEntry.id)-conflict-"),
    "same-day conflict copy should include the specific entry id"
)
sameDayConflictDraft.body = "Updated second conflict draft"
let updatedSameDayConflictURL = try store.saveConflictCopy(sameDayConflictDraft, replacing: sameDayConflictURL)
expect(updatedSameDayConflictURL == sameDayConflictURL, "continued conflict autosave should update one conflict copy")
let updatedSameDayConflictBody = try String(contentsOf: updatedSameDayConflictURL, encoding: .utf8)
expect(updatedSameDayConflictBody.contains("Updated second conflict draft"), "updated conflict copy should preserve latest draft text")
expect(!updatedSameDayConflictBody.contains("Unsaved second draft"), "updated conflict copy should replace stale draft text")

let firstTemplate = JournalTemplate(title: "Trip Recap", body: "## Trip Recap\n- Best moment:\n")
let secondTemplate = JournalTemplate(title: "Morning Check", body: "## Morning\n- Plan:\n")
try store.saveTemplates([firstTemplate, JournalTemplate(title: "   ", body: "ignored"), secondTemplate])
let templates = try store.loadTemplates()
expect(templates.map(\.title) == ["Morning Check", "Trip Recap"], "templates should load sorted and skip unusable entries")
expect(templates.first?.body.contains("Morning") == true, "template body should round-trip")
var updatedTemplate = templates.first!
updatedTemplate.body = "## Morning\n- Weather:\n- Plan:\n"
let updatedTemplates = try store.upsertTemplate(updatedTemplate)
expect(updatedTemplates.count == 2, "updating a template should not duplicate it")
expect(updatedTemplates.first { $0.id == updatedTemplate.id }?.body.contains("Weather") == true, "template update should persist body edits")
let deletedTemplates = try store.deleteTemplate(id: updatedTemplate.id)
expect(deletedTemplates.count == 1, "template delete should remove the selected template")
expect(store.templatesURL().lastPathComponent == "templates.json", "templates should live in a clear root JSON file")

let eastport = JournalLocationName(clusterKey: "10.50,-29.90", name: "Eastport")
let highpoint = JournalLocationName(clusterKey: "12.11,-31.19", name: "Highpoint")
try store.saveLocationNames([highpoint, JournalLocationName(clusterKey: "  ", name: "ignored"), eastport])
let locationNames = try store.loadLocationNames()
expect(locationNames.map(\.name) == ["Eastport", "Highpoint"], "location names should load sorted and skip unusable entries")
expect(locationNames.first?.clusterKey == "10.50,-29.90", "location names should preserve cluster keys")
let updatedLocationNames = try store.upsertLocationName(
    JournalLocationName(clusterKey: "10.50,-29.90", name: "Eastport Downtown")
)
expect(updatedLocationNames.count == 2, "updating a location name should not duplicate it")
expect(updatedLocationNames.first { $0.clusterKey == "10.50,-29.90" }?.name == "Eastport Downtown", "location name update should persist")
let clearedLocationNames = try store.upsertLocationName(
    JournalLocationName(clusterKey: "10.50,-29.90", name: "   ")
)
expect(clearedLocationNames.count == 1, "blanking a location name should remove it")
let deletedLocationNames = try store.deleteLocationName(clusterKey: "12.11,-31.19")
expect(deletedLocationNames.isEmpty, "location name delete should remove the selected place")
expect(store.locationNamesURL().lastPathComponent == "location-names.json", "location names should live in a clear root JSON file")

let unknownA = MediaRef(mediaType: .unknown)
let unknownB = MediaRef(mediaType: .unknown)
expect(unknownA.stableKey == unknownA.stableKey, "stableKey should not change between reads")
expect(unknownA.stableKey == unknownB.stableKey, "metadata fallback should be deterministic")

let legacyMediaJSON = #"""
{
  "cloudIdentifier" : "legacy-cloud",
  "localIdentifier" : "legacy-local",
  "creationDate" : "2026-06-18T12:00:00Z",
  "mediaType" : "photo",
  "filename" : "IMG_LEGACY.HEIC",
  "pixelWidth" : 3024,
  "pixelHeight" : 4032,
  "availabilityStatus" : "localOriginal",
  "availabilityUpdatedAt" : "2026-06-18T12:01:00Z"
}
"""#.data(using: .utf8)!
let legacyDecodedRef = try sidecarDecoder.decode(MediaRef.self, from: legacyMediaJSON)
expect(legacyDecodedRef.schemaVersion == 3, "legacy media refs should migrate to schema v3 when decoded")
expect(legacyDecodedRef.globalKey == "cloud:legacy-cloud", "cloud id should become the cross-device global key")
expect(legacyDecodedRef.originDeviceID == nil, "origin-less legacy media should stay explicitly untrusted")
expect(legacyDecodedRef.localIdentifier == nil, "legacy localIdentifier should be removed from the trusted top-level projection")
expect(legacyDecodedRef.availabilityStatus == nil, "legacy availability should be removed from the trusted top-level projection")
expect(legacyDecodedRef.localIdentifier(forDeviceID: DeviceIdentity.currentID) == nil, "legacy localIdentifier must not be promoted to the current device")
expect(legacyDecodedRef.deviceIdentifiers[DeviceIdentity.currentID] == nil, "legacy localIdentifier must not populate the current-device map")
expect(legacyDecodedRef.availabilityByDevice[DeviceIdentity.currentID] == nil, "legacy availability must not populate the current-device map")
expect(legacyDecodedRef.resolvedAvailabilityStatus == .iCloud, "origin-less legacy availability must resolve conservatively")

let foreignDeviceID = "iphone-test-device"
let crossDeviceGlobalKey = "fingerprint:photo:IMG_9999.HEIC:1781769600:3024:4032:0"
let foreignOnlyRef = MediaRef(
    globalKey: crossDeviceGlobalKey,
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_9999.HEIC",
    pixelWidth: 3024,
    pixelHeight: 4032,
    deviceIdentifiers: [
        foreignDeviceID: MediaDeviceIdentifier(localIdentifier: "iphone-local", displayName: "iPhone")
    ],
    availabilityByDevice: [
        foreignDeviceID: MediaAvailabilityResult(status: .localOriginal)
    ]
)
let currentDeviceResolvedRef = MediaRef(
    globalKey: crossDeviceGlobalKey,
    localIdentifier: "mac-local",
    creationDate: date,
    mediaType: .photo,
    filename: "IMG_9999.HEIC",
    pixelWidth: 3024,
    pixelHeight: 4032,
    availabilityStatus: .iCloud
)
expect(currentDeviceResolvedRef.originDeviceID == DeviceIdentity.currentID, "new media refs should record the current device as origin")
expect(foreignOnlyRef.localIdentifier(forDeviceID: DeviceIdentity.currentID) == nil, "foreign-only media must not expose a current-device local identifier")
let crossDeviceMergedRef = foreignOnlyRef.mergedPreferringCurrentDeviceData(with: currentDeviceResolvedRef)
expect(crossDeviceMergedRef.deviceIdentifiers[foreignDeviceID]?.localIdentifier == "iphone-local", "foreign PhotoKit local id should be preserved")
expect(crossDeviceMergedRef.deviceIdentifiers[DeviceIdentity.currentID]?.localIdentifier == "mac-local", "current device PhotoKit local id should be merged")
expect(crossDeviceMergedRef.availabilityByDevice[foreignDeviceID]?.status == .localOriginal, "foreign device availability should not be overwritten")
expect(crossDeviceMergedRef.availabilityByDevice[DeviceIdentity.currentID]?.status == .iCloud, "current device availability should stay independent")

let cache = try SearchCache(url: root.appendingPathComponent("cache.sqlite"))
try cache.rebuild(from: [loaded])
let results = try cache.search("Harbour")
expect(results.count == 1, "search failed")
expect(results.first?.date == "2026-06-18", "search returned wrong date")

let streakCalendar = Calendar(identifier: .gregorian)
let streakEntries = [
    JournalEntry(date: DateFormatting.day(from: "2026-06-01", calendar: streakCalendar)!, calendar: streakCalendar),
    JournalEntry(date: DateFormatting.day(from: "2026-06-02", calendar: streakCalendar)!, calendar: streakCalendar),
    JournalEntry(date: DateFormatting.day(from: "2026-06-04", calendar: streakCalendar)!, calendar: streakCalendar),
    JournalEntry(date: DateFormatting.day(from: "2026-06-05", calendar: streakCalendar)!, calendar: streakCalendar),
    JournalEntry(date: DateFormatting.day(from: "2026-06-06", calendar: streakCalendar)!, calendar: streakCalendar)
]
let streak = JournalStreakCalculator.summarize(
    entries: streakEntries,
    through: DateFormatting.day(from: "2026-06-06", calendar: streakCalendar)!,
    calendar: streakCalendar
)
expect(streak.currentStreak == 3, "current streak should count consecutive days through selected date")
expect(streak.longestStreak == 3, "longest streak should find the longest consecutive run")
expect(streak.totalDays == 5, "streak total days should count unique saved days")
expect(streak.lastEntryDateString == "2026-06-06", "streak should report latest saved day")
let brokenStreak = JournalStreakCalculator.summarize(
    entries: streakEntries,
    through: DateFormatting.day(from: "2026-06-07", calendar: streakCalendar)!,
    calendar: streakCalendar
)
expect(brokenStreak.currentStreak == 0, "current streak should be zero when selected date has no entry")

print("LocalJournal smoke checks passed")
    }
}
