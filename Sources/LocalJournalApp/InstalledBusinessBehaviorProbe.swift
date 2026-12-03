import Foundation
import LocalJournalCore

#if os(iOS)
import UIKit
#endif

/// Opt-in installed-app business behavior acceptance for the dedicated local
/// test hosts. The probe runs through the same `JournalAppModel` instance that
/// backs the rendered app, but it never asks XCTest, Accessibility, Photos, or
/// iCloud for permission. Shell gates provide a fresh ownership-fenced journal
/// root and remove it after each run.
@MainActor
enum InstalledBusinessBehaviorProbe {
    private struct Payload: Codable {
        var ok: Bool
        var platform: String
        var bundleIdentifier: String
        var executed: Int
        var passed: Int
        var activeEntryCount: Int
        var trashEntryCount: Int
        var templateCount: Int
        var elapsedMilliseconds: Double
        var cases: [String]
    }

    private struct ProbeFailure: Error {
        var stage: String
    }

    static var isRequested: Bool {
        #if UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_INSTALLED_BEHAVIOR_PROBE"
        ] == "1"
        #else
        false
        #endif
    }

    static func exitCodeIfRequested(model: JournalAppModel) async -> Int32? {
        guard isRequested else { return nil }

        #if UI_TEST_SUPPORT
        let startedAt = DispatchTime.now().uptimeNanoseconds
        var passedCases: [String] = []
        do {
            try validateIsolationEnvironment()
            let initialBrowseMode = model.journalBrowseMode
            let initialListFilter = model.entryListFilter
            let initialSearchText = model.searchText
            let initialSelectedTag = model.selectedTag
            defer {
                model.journalBrowseMode = initialBrowseMode
                model.entryListFilter = initialListFilter
                model.searchText = initialSearchText
                model.selectedTag = initialSelectedTag
            }
            // The journal root is fresh, but UI projection preferences are
            // process-scoped and can outlive a previous local-host run through
            // cfprefsd. Start every behavior probe from an explicit projection
            // so a remembered Photos/Map/filter state cannot mask business
            // mutations or turn the gate into a retry-dependent result.
            model.showJournalEntries()
            model.journalBrowseMode = .timeline
            model.entryListFilter = .all
            model.searchText = ""
            model.selectedTag = nil

            try await require(
                model.canMutateJournal,
                stage: "isolated-startup-writer"
            )
            try await require(
                model.entries.isEmpty && model.trashEntries.isEmpty,
                stage: "isolated-startup-empty"
            )
            passedCases.append("isolated-startup")

            let calendar = Calendar(identifier: .gregorian)
            let date = calendar.date(
                from: DateComponents(year: 2026, month: 7, day: 13)
            ) ?? Date(timeIntervalSince1970: 1_783_900_800)

            try await require(
                await model.createOrOpenEntry(on: date),
                stage: "first-create"
            )
            let firstSaved = try await saveSelectedEntry(
                model: model,
                title: "Installed behavior first",
                body: "First isolated body.",
                stage: "first-save"
            )

            try await require(
                await model.createOrOpenEntry(on: date),
                stage: "same-day-open"
            )
            try await require(
                model.entries.count == 1
                    && model.selectedEntry.id == firstSaved.entry.id,
                stage: "same-day-idempotence"
            )
            let secondDate = calendar.date(byAdding: .day, value: 1, to: date)
                ?? date.addingTimeInterval(86_400)
            try await require(
                await model.createOrOpenEntry(on: secondDate),
                stage: "second-day-create"
            )
            let secondSaved = try await saveSelectedEntry(
                model: model,
                title: "Installed behavior second",
                body: "Second isolated body.",
                stage: "second-save"
            )
            try await require(
                model.entries.count == 2
                    && Set(model.entries.map(\.id)).count == 2
                    && model.entries.contains {
                        calendar.isDate($0.date, inSameDayAs: date)
                    }
                    && model.entries.contains {
                        calendar.isDate($0.date, inSameDayAs: secondDate)
                    },
                stage: "daily-entry-identity"
            )
            passedCases.append("create-open-same-day-and-next-day")

            try await require(
                await model.saveTemplate(
                    id: nil,
                    title: "Installed behavior template",
                    body: "## Installed behavior prompt"
                ) && model.customTemplates.count == 1
                    && model.customTemplates[0].insertionSnippet
                        == "## Installed behavior prompt",
                stage: "template-persistence"
            )
            passedCases.append("custom-template")

            await model.select(entry: secondSaved.entry, refreshMedia: false)
            await model.setEntryStarred(true, entry: firstSaved.entry)
            try await require(
                model.entries.first(where: { $0.id == firstSaved.entry.id })?
                    .sidecar.isStarred == true,
                stage: "star-mutation"
            )
            model.entryListFilter = .starred
            try await require(
                model.filteredEntries.map(\.id) == [firstSaved.entry.id],
                stage: "star-filter"
            )
            model.entryListFilter = .all
            passedCases.append("star-and-filter")

            guard let firstCurrent = model.entries.first(where: {
                $0.id == firstSaved.entry.id
            }) else {
                throw ProbeFailure(stage: "media-select")
            }
            await model.select(entry: firstCurrent, refreshMedia: false)
            let media = MediaRef(
                globalKey: "installed-behavior-media",
                creationDate: date.addingTimeInterval(3_600),
                mediaType: .photo,
                filename: "installed-behavior.heic",
                pixelWidth: 3_024,
                pixelHeight: 4_032,
                availabilityStatus: .unavailable,
                availabilityDetail: "isolated behavior fixture"
            )
            model.addMediaToEntry(media)
            try await require(
                await waitUntil {
                    model.entries.first(where: { $0.id == firstSaved.entry.id })?
                        .sidecar.mediaRefs.contains(where: {
                            $0.representsSameMedia(as: media)
                        }) == true
                },
                stage: "media-add"
            )
            model.entryListFilter = .media
            try await require(
                model.filteredEntries.map(\.id) == [firstSaved.entry.id],
                stage: "media-filter"
            )
            model.removeMediaFromEntry(media)
            try await require(
                await waitUntil {
                    model.entries.first(where: { $0.id == firstSaved.entry.id })?
                        .sidecar.hiddenMedia.contains(where: {
                            $0.representsSameMedia(as: media)
                        }) == true
                },
                stage: "media-remove"
            )
            model.restoreMediaToEntry(media)
            try await require(
                await waitUntil {
                    guard let entry = model.entries.first(where: {
                        $0.id == firstSaved.entry.id
                    }) else { return false }
                    return entry.sidecar.mediaRefs.contains(where: {
                        $0.representsSameMedia(as: media)
                    }) && !entry.sidecar.hiddenMedia.contains(where: {
                        $0.representsSameMedia(as: media)
                    })
                },
                stage: "media-restore"
            )
            model.entryListFilter = .all
            passedCases.append("media-add-remove-restore")

            model.journalBrowseMode = .photos
            try await require(
                model.filteredEntries.map(\.id) == [firstSaved.entry.id],
                stage: "photos-browse"
            )
            model.journalBrowseMode = .calendar
            try await require(model.filteredEntries.count == 2, stage: "calendar-browse")
            model.journalBrowseMode = .timeline
            passedCases.append("browse-projections")

            guard let refreshedFirst = model.entries.first(where: {
                $0.id == firstSaved.entry.id
            }) else {
                throw ProbeFailure(stage: "trash-select")
            }
            await model.select(entry: refreshedFirst, refreshMedia: false)
            await model.moveSelectedEntryToTrash()
            try await require(
                model.entries.count == 1 && model.trashEntries.count == 1,
                stage: "move-to-trash"
            )
            model.showTrash()
            await model.restoreSelectedEntryFromTrash()
            try await require(
                model.entries.count == 2 && model.trashEntries.isEmpty,
                stage: "restore-from-trash"
            )
            passedCases.append("trash-and-restore")

            guard let refreshedSecond = model.entries.first(where: {
                $0.id == secondSaved.entry.id
            }) else {
                throw ProbeFailure(stage: "delete-select")
            }
            await model.select(entry: refreshedSecond, refreshMedia: false)
            await model.moveSelectedEntryToTrash()
            model.showTrash()
            await model.permanentlyDeleteSelectedEntry()
            try await require(
                model.entries.count == 1 && model.trashEntries.isEmpty,
                stage: "permanent-delete"
            )
            passedCases.append("permanent-delete")

            let reloaded = JournalAppModel()
            await reloaded.start()
            try await require(
                await waitUntil {
                    reloaded.canMutateJournal
                        && reloaded.entries.count == 1
                        && reloaded.trashEntries.isEmpty
                        && reloaded.customTemplates.count == 1
                        && reloaded.entries[0].sidecar.isStarred
                        && reloaded.entries[0].sidecar.mediaRefs.contains(where: {
                            $0.representsSameMedia(as: media)
                        })
                },
                stage: "relaunch-persistence"
            )
            passedCases.append("relaunch-persistence")

            let elapsedMilliseconds = Double(
                DispatchTime.now().uptimeNanoseconds - startedAt
            ) / 1_000_000
            let payload = Payload(
                ok: true,
                platform: platformName,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                executed: passedCases.count,
                passed: passedCases.count,
                activeEntryCount: reloaded.entries.count,
                trashEntryCount: reloaded.trashEntries.count,
                templateCount: reloaded.customTemplates.count,
                elapsedMilliseconds: elapsedMilliseconds,
                cases: passedCases
            )
            emit(payload)
            return 0
        } catch let failure as ProbeFailure {
            fputs(
                "LOCALJOURNAL_INSTALLED_BEHAVIOR_ERROR "
                    + "stage=\(failure.stage) "
                    + "active=\(model.entries.count) "
                    + "trash=\(model.trashEntries.count) "
                    + "selected=\(model.selectedEntryIDs.count) "
                    + "starred=\(model.entries.filter { $0.sidecar.isStarred }.count) "
                    + "filtered=\(model.filteredEntries.count) "
                    + "mode=\(model.journalBrowseMode.rawValue) "
                    + "filter=\(model.entryListFilter.rawValue) "
                    + "status=\(model.statusMessage.replacingOccurrences(of: " ", with: "_"))\n",
                stderr
            )
            fflush(stderr)
            return 2
        } catch {
            fputs("LOCALJOURNAL_INSTALLED_BEHAVIOR_ERROR stage=unexpected\n", stderr)
            fflush(stderr)
            return 2
        }
        #else
        return nil
        #endif
    }

    #if UI_TEST_SUPPORT
    private static var hasPhotoKitDisableTestCapability: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1"
        #else
        false
        #endif
    }

    private static var hasAutosaveDisableTestCapability: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_AUTOSAVE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE"
        ] == "1"
        #else
        false
        #endif
    }

    private static func validateIsolationEnvironment() throws {
        let environment = ProcessInfo.processInfo.environment
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? ""
        let allowedBundles: Set<String> = [
            DaypostIdentity.bundleIdentifier("LocalJournal.local"),
            DaypostIdentity.bundleIdentifier("LocalJournalUITestHost"),
        ]
        guard allowedBundles.contains(bundleIdentifier),
              environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              Self.hasPhotoKitDisableTestCapability,
              Self.hasAutosaveDisableTestCapability,
              environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] != "1",
              let suffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
              !suffix.isEmpty,
              let token = environment[
                "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
              ],
              UUID(uuidString: token) != nil
        else {
            throw ProbeFailure(stage: "isolation-contract")
        }
    }

    private static func saveSelectedEntry(
        model: JournalAppModel,
        title: String,
        body: String,
        stage: String
    ) async throws -> VersionedEntry {
        guard let logicalID = model.selectedEntry.sidecar.logicalEntryID,
              let rootID = model.journalRepositoryRootID,
              let base = model.draftVersion(logicalID: logicalID)
        else {
            throw ProbeFailure(stage: "\(stage)-identity")
        }
        let recovery = JournalDraftRecoveryRecord(
            rootID: rootID,
            editorInstanceID: UUID(),
            generation: 1,
            entryID: logicalID,
            date: model.selectedEntry.date,
            title: title,
            body: body,
            baseRevision: base.revision
        )
        guard await model.saveDraftRecoveryRecord(recovery) else {
            throw ProbeFailure(stage: "\(stage)-recovery")
        }
        model.updateEditorDraftState(
            isDirty: true,
            rootSessionGeneration: model.journalRootSessionGeneration
        )
        let outcome = await model.saveEntry(
            entryID: model.selectedEntry.id,
            logicalEntryID: logicalID,
            date: model.selectedEntry.date,
            title: title,
            body: body,
            base: base,
            recoveryRecord: recovery
        )
        guard case .saved(let saved) = outcome else {
            throw ProbeFailure(stage: stage)
        }
        model.adoptSavedEntry(saved)
        model.updateEditorDraftState(
            isDirty: false,
            rootSessionGeneration: model.journalRootSessionGeneration
        )
        return saved
    }

    private static func waitUntil(
        attempts: Int = 150,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<attempts {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    private static func require(
        _ condition: @autoclosure () async -> Bool,
        stage: String
    ) async throws {
        guard await condition() else { throw ProbeFailure(stage: stage) }
    }

    private static var platformName: String {
        #if os(macOS)
        "macOS"
        #elseif os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
        #else
        "unknown"
        #endif
    }

    private static func emit(_ payload: Payload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8)
        else {
            fputs("LOCALJOURNAL_INSTALLED_BEHAVIOR_ERROR stage=encode\n", stderr)
            fflush(stderr)
            return
        }
        print("LOCALJOURNAL_INSTALLED_BEHAVIOR_BEGIN")
        print(json)
        print("LOCALJOURNAL_INSTALLED_BEHAVIOR_END")
        fflush(stdout)
    }
    #endif
}
