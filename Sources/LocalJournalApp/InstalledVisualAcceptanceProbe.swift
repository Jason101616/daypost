import Foundation
import LocalJournalCore

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Opt-in visual-state preparation and app-window capture for the dedicated
/// local/test-host apps. The probe writes the snapshot before its bounded
/// readiness payload. No XCTest, Accessibility automation, Photos access,
/// iCloud entitlement, or production bundle participates.
@MainActor
enum InstalledVisualAcceptanceProbe {
    static let readyFileName = ".localjournal-installed-visual-ready-v1.json"
    static let errorFileName = ".localjournal-installed-visual-error-v1.txt"
    static let snapshotFileName = ".localjournal-installed-visual-snapshot-v1.png"

    enum Scenario: String, CaseIterable, Sendable {
        case timeline
        case calendar
        case photos
        case map
        case editor
        case entryTools = "entry-tools"
        case mediaTools = "media-tools"
        case prompts
        case settings
        case trash
        case onThisDay = "on-this-day"
        case newEntry = "new-entry"
    }

    private struct Payload: Codable {
        var ready: Bool
        var platform: String
        var bundleIdentifier: String
        var scenario: String
        var activeEntryCount: Int
        var trashEntryCount: Int
        var templateCount: Int
    }

    private struct ProbeFailure: Error {
        var stage: String
    }

    static var isRequested: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_VISUAL_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_INSTALLED_VISUAL_PROBE"
        ] == "1"
        #else
        false
        #endif
    }

    static var requestedScenario: Scenario? {
        guard isRequested else { return nil }
        return ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_INSTALLED_VISUAL_SCENARIO"
        ].flatMap(Scenario.init(rawValue:))
    }

    /// Returns an exit code when an explicitly requested scenario fails its
    /// isolation/preparation/capture contract, or zero when auto-exit is set.
    /// Otherwise a successful snapshot leaves the app open for inspection.
    static func exitCodeIfPreparationFails(model: JournalAppModel) async -> Int32? {
        guard isRequested else { return nil }

        #if UI_TEST_SUPPORT || LOCALJOURNAL_VISUAL_SUPPORT
        do {
            guard let scenario = requestedScenario else {
                throw ProbeFailure(stage: "scenario")
            }
            try validateIsolationEnvironment()
            let seeded = try await seed(model: model, scenario: scenario)
            try await configure(
                model: model,
                scenario: scenario,
                seeded: seeded
            )
            // Let the model transition reach SwiftUI and commit a stable frame
            // before declaring the physical display ready for capture.
            try? await Task.sleep(for: .milliseconds(450))
            #if os(iOS)
            try captureAppWindow(model: model, scenario: scenario)
            #elseif os(macOS)
            try captureMacWindow(model: model, scenario: scenario)
            #endif
            let payload = Payload(
                ready: true,
                platform: platformName,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                scenario: scenario.rawValue,
                activeEntryCount: model.entries.count,
                trashEntryCount: model.trashEntries.count,
                templateCount: model.customTemplates.count
            )
            try writeReadinessFile(payload, model: model)
            emit(payload)
            return ProcessInfo.processInfo.environment[
                "LOCALJOURNAL_INSTALLED_VISUAL_AUTO_EXIT"
            ] == "1" ? 0 : nil
        } catch let failure as ProbeFailure {
            writeFailureFile(stage: failure.stage, model: model)
            fputs(
                "LOCALJOURNAL_INSTALLED_VISUAL_ERROR stage=\(failure.stage)\n",
                stderr
            )
            fflush(stderr)
            return 2
        } catch {
            writeFailureFile(stage: "unexpected", model: model)
            fputs("LOCALJOURNAL_INSTALLED_VISUAL_ERROR stage=unexpected\n", stderr)
            fflush(stderr)
            return 2
        }
        #else
        return nil
        #endif
    }

    #if UI_TEST_SUPPORT || LOCALJOURNAL_VISUAL_SUPPORT
    private struct SeededEntries {
        var today: JournalEntry
        var previousDay: JournalEntry
        var previousYear: JournalEntry
    }

    private static var hasPhotoKitDisableTestCapability: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1"
        #else
        false
        #endif
    }

    private static func validateIsolationEnvironment() throws {
        let environment = ProcessInfo.processInfo.environment
        let allowedBundles: Set<String> = [
            DaypostIdentity.bundleIdentifier("LocalJournal.local"),
            DaypostIdentity.bundleIdentifier("LocalJournalUITestHost"),
            DaypostIdentity.bundleIdentifier("LocalJournalVisualHost"),
        ]
        guard allowedBundles.contains(Bundle.main.bundleIdentifier ?? ""),
              environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              Self.hasPhotoKitDisableTestCapability,
              environment[
                  "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX"
              ] == "1",
              environment[
                  "LOCALJOURNAL_UI_TEST_DISABLE_DEVICE_NAME_LOOKUP"
              ] == "1",
              environment["LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE"] == "1",
              environment["LOCALJOURNAL_INSTALLED_BEHAVIOR_PROBE"] != "1",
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

    private static func seed(
        model: JournalAppModel,
        scenario: Scenario
    ) async throws -> SeededEntries {
        // Window presentation can precede the isolated writer's bounded
        // activation on a cold launch. Wait for the same model state the UI
        // relies on instead of racing startup and reporting a false failure.
        guard await waitUntil(condition: { model.canMutateJournal }) else {
            let stage: String
            if model.journalRepositoryRootID == nil {
                stage = "writer-root"
            } else if model.journalFolderHealth.isWritable {
                stage = "writer-session"
            } else {
                stage = "writer-availability"
            }
            let diagnostic = model.statusMessage
                .lowercased()
                .unicodeScalars
                .map { CharacterSet.alphanumerics.contains($0) ? Character($0) : "-" }
            let boundedDiagnostic = String(diagnostic.prefix(120))
            fputs(
                "LOCALJOURNAL_INSTALLED_VISUAL_WRITER_STATE \(boundedDiagnostic)\n",
                stderr
            )
            fflush(stderr)
            throw ProbeFailure(stage: stage)
        }
        try await require(
            model.entries.isEmpty && model.trashEntries.isEmpty,
            stage: "empty-root"
        )

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let today = calendar.startOfDay(for: Date())
        guard let previousDay = calendar.date(
            byAdding: .day,
            value: -1,
            to: today
        ), let previousYear = calendar.date(
            byAdding: .year,
            value: -1,
            to: today
        ) else {
            throw ProbeFailure(stage: "dates")
        }

        let todaySaved = try await createAndSave(
            model: model,
            date: today,
            title: scenario == .editor
                ? "Editor visual acceptance"
                : "Permission-free visual acceptance",
            body: scenario == .editor
                ? "Current-source iPhone and Mac editor checkpoint."
                : "Current-source iPhone and Mac visual checkpoint.",
            stage: "today"
        )
        let previousDaySaved = try await createAndSave(
            model: model,
            date: previousDay,
            title: "Architecture migration checkpoint",
            body: "Isolated journal root. The real journal remains read-only.",
            stage: "previous-day"
        )
        let previousYearSaved = try await createAndSave(
            model: model,
            date: previousYear,
            title: "On This Day visual fixture",
            body: "A prior-year entry for memories presentation.",
            stage: "previous-year"
        )

        // Exercise lifecycle presentation while the editor is still clean.
        // Media fixture mutations below intentionally update the selected
        // entry and must not become an accidental prerequisite for Trash.
        if scenario == .trash {
            guard let trashCandidate = model.entries.first(where: {
                $0.id == previousDaySaved.entry.id
            }) else {
                throw ProbeFailure(stage: "trash-selection")
            }
            // Use the same context-menu lifecycle path the list owns. It does
            // not require changing the current editor selection, so startup
            // refresh timing cannot trip the editor leave guard.
            await model.moveContextEntriesToTrash(anchor: trashCandidate)
            try await require(
                model.entries.count == 2 && model.trashEntries.count == 1,
                stage: "trash"
            )
        }

        guard let currentToday = model.entries.first(where: {
            $0.id == todaySaved.entry.id
        }) else {
            throw ProbeFailure(stage: "today-selection")
        }
        await model.select(entry: currentToday, refreshMedia: false)
        let media = MediaRef(
            globalKey: "installed-visual-media",
            creationDate: today.addingTimeInterval(3_600),
            mediaType: .photo,
            filename: "installed-visual.heic",
            pixelWidth: 3_024,
            pixelHeight: 4_032,
            latitude: 47.6062,
            longitude: -122.3321,
            availabilityStatus: .unavailable,
            availabilityDetail: "isolated visual fixture"
        )
        model.addMediaToEntry(media)
        try await require(
            await waitUntil {
                model.entries.first(where: { $0.id == todaySaved.entry.id })?
                    .sidecar.mediaRefs.contains(where: {
                        $0.representsSameMedia(as: media)
                    }) == true
            },
            stage: "media"
        )
        try await require(
            await model.saveTemplate(
                id: nil,
                title: "Visual reflection",
                body: "## What stood out today?"
            ),
            stage: "template"
        )

        guard let refreshedToday = model.entries.first(where: {
            $0.id == todaySaved.entry.id
        }), let refreshedPreviousYear = model.entries.first(where: {
            $0.id == previousYearSaved.entry.id
        }) else {
            throw ProbeFailure(stage: "refresh")
        }
        let refreshedPreviousDay = model.entries.first(where: {
            $0.id == previousDaySaved.entry.id
        }) ?? previousDaySaved.entry
        return SeededEntries(
            today: refreshedToday,
            previousDay: refreshedPreviousDay,
            previousYear: refreshedPreviousYear
        )
    }

    private static func configure(
        model: JournalAppModel,
        scenario: Scenario,
        seeded: SeededEntries
    ) async throws {
        model.entryListFilter = .all
        switch scenario {
        case .timeline:
            model.showJournalEntries()
            model.journalBrowseMode = .timeline
            await model.select(entry: seeded.today, refreshMedia: false)
        case .calendar:
            model.showJournalEntries()
            model.journalBrowseMode = .calendar
            await model.select(entry: seeded.today, refreshMedia: false)
        case .photos:
            model.showJournalEntries()
            model.journalBrowseMode = .photos
            await model.select(entry: seeded.today, refreshMedia: false)
        case .map:
            model.showJournalEntries()
            model.journalBrowseMode = .map
            await model.select(entry: seeded.today, refreshMedia: false)
        case .editor, .entryTools, .mediaTools:
            model.showJournalEntries()
            await model.select(entry: seeded.today, refreshMedia: false)
        case .prompts, .settings, .newEntry:
            model.showJournalEntries()
            await model.select(entry: seeded.today, refreshMedia: false)
        case .trash:
            model.showTrash()
            try await require(
                model.isShowingTrash && model.trashEntries.count == 1,
                stage: "trash-presentation"
            )
        case .onThisDay:
            await model.openTodayMemories()
            try await require(
                model.isShowingTodayMemories,
                stage: "memories-presentation"
            )
        }
    }

    private static func createAndSave(
        model: JournalAppModel,
        date: Date,
        title: String,
        body: String,
        stage: String
    ) async throws -> VersionedEntry {
        try await require(
            await model.createOrOpenEntry(on: date),
            stage: "\(stage)-create"
        )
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
            throw ProbeFailure(stage: "\(stage)-save")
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

    private static func writeReadinessFile(
        _ payload: Payload,
        model: JournalAppModel
    ) throws {
        let root = try validatedProbeRoot(model: model)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(payload)
            try data.write(
                to: root.appendingPathComponent(readyFileName),
                options: [.atomic, .completeFileProtectionUnlessOpen]
            )
        } catch {
            throw ProbeFailure(stage: "readiness-file")
        }
    }

    #if os(iOS)
    private static func captureAppWindow(
        model: JournalAppModel,
        scenario: Scenario
    ) throws {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !$0.isHidden && $0.alpha > 0 && $0.windowLevel == .normal }
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first,
              window.bounds.width >= 300,
              window.bounds.height >= 300
        else {
            throw ProbeFailure(stage: "snapshot-window")
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = window.screen.scale
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        let image = renderer.image { context in
            UIColor.systemBackground.setFill()
            context.fill(window.bounds)
            switch scenario {
            case .entryTools, .mediaTools, .settings, .newEntry:
                window.drawHierarchy(
                    in: window.bounds,
                    afterScreenUpdates: true
                )
            default:
                window.layer.render(in: context.cgContext)
            }
        }
        guard let data = image.pngData(), data.count >= 20_000 else {
            throw ProbeFailure(stage: "snapshot-data")
        }
        do {
            try data.write(
                to: try validatedProbeRoot(model: model)
                    .appendingPathComponent(snapshotFileName),
                options: [.atomic, .completeFileProtectionUnlessOpen]
            )
        } catch let failure as ProbeFailure {
            throw failure
        } catch {
            throw ProbeFailure(stage: "snapshot-file")
        }
    }
    #endif

    #if os(macOS)
    private static func captureMacWindow(
        model: JournalAppModel,
        scenario: Scenario
    ) throws {
        let visibleWindows = NSApp.windows.filter {
            $0.isVisible && $0.alphaValue > 0
        }
        let mainWindow = visibleWindows.first(where: {
            $0.identifier?.rawValue == "LocalJournalMainWindow"
        })
        let presentedWindow = visibleWindows.first(where: {
            $0.sheetParent != nil
        })
        let popoverWindow = visibleWindows.first(where: {
            $0 !== mainWindow
                && $0.sheetParent == nil
                && ($0.parent != nil || $0.level != .normal)
                && ($0.contentView?.bounds.width ?? 0) >= 240
                && ($0.contentView?.bounds.height ?? 0) >= 200
        })
        let window = scenario == .newEntry
            ? (popoverWindow ?? presentedWindow ?? NSApp.keyWindow ?? mainWindow)
            : (presentedWindow ?? NSApp.keyWindow ?? mainWindow)
        let minimumWidth: CGFloat = scenario == .newEntry ? 240 : 300
        let minimumHeight: CGFloat = scenario == .newEntry ? 200 : 300
        guard let view = window?.contentView,
              view.bounds.width >= minimumWidth,
              view.bounds.height >= minimumHeight,
              let representation = view.bitmapImageRepForCachingDisplay(
                  in: view.bounds
              )
        else {
            throw ProbeFailure(stage: "snapshot-window")
        }
        view.layoutSubtreeIfNeeded()
        if let context = NSGraphicsContext(
            bitmapImageRep: representation
        ) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        view.cacheDisplay(in: view.bounds, to: representation)
        guard let flattened = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: representation.pixelsWide,
            pixelsHigh: representation.pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let flattenedContext = NSGraphicsContext(
            bitmapImageRep: flattened
        ) else {
            throw ProbeFailure(stage: "snapshot-flatten")
        }
        let outputBounds = NSRect(
            x: 0,
            y: 0,
            width: representation.pixelsWide,
            height: representation.pixelsHigh
        )
        flattened.size = outputBounds.size
        representation.size = outputBounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flattenedContext
        NSColor.windowBackgroundColor.setFill()
        outputBounds.fill()
        representation.draw(
            in: outputBounds,
            from: outputBounds,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: nil
        )
        NSGraphicsContext.restoreGraphicsState()
        guard let data = flattened.representation(
            using: .png,
            properties: [:]
        ), data.count >= 20_000 else {
            throw ProbeFailure(stage: "snapshot-data")
        }
        do {
            try data.write(
                to: try validatedProbeRoot(model: model)
                    .appendingPathComponent(snapshotFileName),
                options: [.atomic, .completeFileProtectionUnlessOpen]
            )
        } catch let failure as ProbeFailure {
            throw failure
        } catch {
            throw ProbeFailure(stage: "snapshot-file")
        }
    }
    #endif

    private static func writeFailureFile(
        stage: String,
        model: JournalAppModel
    ) {
        guard let root = try? validatedProbeRoot(model: model) else { return }
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-")
        )
        let boundedStage = String(
            stage.unicodeScalars.filter { allowed.contains($0) }.prefix(64)
        )
        try? Data("stage=\(boundedStage)\n".utf8).write(
            to: root.appendingPathComponent(errorFileName),
            options: [.atomic, .completeFileProtectionUnlessOpen]
        )
    }

    private static func validatedProbeRoot(
        model: JournalAppModel
    ) throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        guard let suffix = environment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"],
              let documents = JournalStore.isolatedUITestDocumentsRootURL(
                  environment: environment
              )
        else {
            throw ProbeFailure(stage: "readiness-root")
        }
        let expected = documents
            .appendingPathComponent(
                "LocalJournalUITests-\(suffix)",
                isDirectory: true
            )
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let actual = model.store.rootURL
            .standardizedFileURL
            .resolvingSymlinksInPath()
        guard actual == expected else {
            throw ProbeFailure(stage: "readiness-root")
        }
        return actual
    }

    private static func emit(_ payload: Payload) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload),
              let json = String(data: data, encoding: .utf8)
        else {
            fputs("LOCALJOURNAL_INSTALLED_VISUAL_ERROR stage=encode\n", stderr)
            fflush(stderr)
            return
        }
        fputs("LOCALJOURNAL_INSTALLED_VISUAL_READY \(json)\n", stdout)
        fflush(stdout)
    }
    #endif
}
