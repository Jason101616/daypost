import LocalJournalCore
import Foundation
import SwiftUI

#if os(iOS)
import UIKit
#endif

#if canImport(Darwin)
import Darwin
#endif

private func makeDiagnosticJournalStore() -> JournalStore {
    #if LOCALJOURNAL_LOCAL_BUILD && os(macOS)
    return JournalStore(rootURL: JournalStore.localDevelopmentRootURL())
    #else
    #if os(iOS)
    if let appICloudRoot = JournalStore.appICloudRootURL() {
        return JournalStore(rootURL: appICloudRoot)
    }
    #endif
    return JournalStore()
    #endif
}

private enum SyncDiagnostic {
    private struct Payload: Codable {
        var ok: Bool
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
        var isAppICloudContainerRoot: Bool
        var activeEntryCount: Int
        var trashEntryCount: Int
        var activeMediaReferenceCount: Int
        var trashMediaReferenceCount: Int
        var activeStarredEntryCount: Int
        var controlPlaneDirectoryExists: Bool
        var controlPlaneJSONCount: Int
        var controlPlaneReadableJSONCount: Int
    }

    static var isRequested: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        return arguments.contains("--sync-diagnostic")
            || environment["LOCALJOURNAL_SYNC_DIAGNOSTIC"] == "1"
    }

    static func exitCodeIfRequested() -> Int32? {
        guard isRequested else { return nil }

        do {
            let store = makeDiagnosticJournalStore()
            let activeEntries = try store.loadEntries()
            let trashEntries = try store.loadTrashEntries()
            let controlPlaneRoot = store.rootURL.appendingPathComponent(
                ".localjournal",
                isDirectory: true
            )
            var isDirectory: ObjCBool = false
            let controlPlaneDirectoryExists = FileManager.default.fileExists(
                atPath: controlPlaneRoot.path,
                isDirectory: &isDirectory
            ) && isDirectory.boolValue
            var controlPlaneJSONCount = 0
            var controlPlaneReadableJSONCount = 0
            if controlPlaneDirectoryExists,
               let enumerator = FileManager.default.enumerator(
                   at: controlPlaneRoot,
                   includingPropertiesForKeys: [.isRegularFileKey],
                   options: []
               ) {
                for case let url as URL in enumerator
                    where url.pathExtension.lowercased() == "json" {
                    controlPlaneJSONCount += 1
                    if (try? Data(contentsOf: url, options: .mappedIfSafe)) != nil {
                        controlPlaneReadableJSONCount += 1
                    }
                }
            }
            let payload = Payload(
                ok: true,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier,
                isAppICloudContainerRoot: JournalStore.isAppICloudContainerRoot(store.rootURL),
                activeEntryCount: activeEntries.count,
                trashEntryCount: trashEntries.count,
                activeMediaReferenceCount: activeEntries.reduce(0) {
                    $0 + $1.sidecar.mediaRefs.count
                },
                trashMediaReferenceCount: trashEntries.reduce(0) {
                    $0 + $1.sidecar.mediaRefs.count
                },
                activeStarredEntryCount: activeEntries.reduce(0) {
                    $0 + ($1.sidecar.isStarred ? 1 : 0)
                },
                controlPlaneDirectoryExists: controlPlaneDirectoryExists,
                controlPlaneJSONCount: controlPlaneJSONCount,
                controlPlaneReadableJSONCount: controlPlaneReadableJSONCount
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            if let json = String(data: data, encoding: .utf8) {
                print("LOCALJOURNAL_SYNC_DIAGNOSTIC_BEGIN")
                print(json)
                print("LOCALJOURNAL_SYNC_DIAGNOSTIC_END")
            }
            return 0
        } catch {
            fputs("LOCALJOURNAL_SYNC_DIAGNOSTIC_ERROR read-failed\n", stderr)
            return 2
        }
    }
}

#if os(macOS)
/// Supervised compatibility repair for development builds that created V4
/// baselines by re-encoding legacy media sidecars. It is intentionally absent
/// from normal startup and requires both an exact expected count and an
/// operator-confirmed backup. Every event hash is validated before any write,
/// every replacement must decode to the same sidecar under the originating
/// Mac install identity, and each independent sidecar replacement is atomic
/// and idempotent.
private enum LegacyBaselineSidecarRepairDiagnostic {
    private struct Replacement {
        var url: URL
        var data: Data
    }

    private static func publiclyEquivalent(
        _ left: MediaRef,
        _ right: MediaRef
    ) -> Bool {
        left.schemaVersion == right.schemaVersion
            && left.globalKey == right.globalKey
            && left.cloudIdentifier == right.cloudIdentifier
            && left.localIdentifier == right.localIdentifier
            && left.originDeviceID == right.originDeviceID
            && left.creationDate == right.creationDate
            && left.mediaType == right.mediaType
            && left.duration == right.duration
            && left.filename == right.filename
            && left.pixelWidth == right.pixelWidth
            && left.pixelHeight == right.pixelHeight
            && left.externalPath == right.externalPath
            && left.externalBookmark == right.externalBookmark
            && left.externalFileSize == right.externalFileSize
            && left.externalContentHash == right.externalContentHash
            && left.latitude == right.latitude
            && left.longitude == right.longitude
            && left.availabilityStatus == right.availabilityStatus
            && left.availabilityProgress == right.availabilityProgress
            && left.availabilityUpdatedAt == right.availabilityUpdatedAt
            && left.availabilityDetail == right.availabilityDetail
            && left.deviceIdentifiers == right.deviceIdentifiers
            && left.availabilityByDevice == right.availabilityByDevice
    }

    private static func publiclyEquivalent(
        _ left: [MediaRef],
        _ right: [MediaRef]
    ) -> Bool {
        left.count == right.count
            && zip(left, right).allSatisfy {
                publiclyEquivalent($0.0, $0.1)
            }
    }

    private static func publiclyEquivalent(
        _ left: JournalSidecar,
        _ right: JournalSidecar
    ) -> Bool {
        left.schemaVersion == right.schemaVersion
            && left.entryID == right.entryID
            && left.date == right.date
            && left.title == right.title
            && left.isStarred == right.isStarred
            && publiclyEquivalent(left.pinnedMedia, right.pinnedMedia)
            && publiclyEquivalent(left.hiddenMedia, right.hiddenMedia)
            && publiclyEquivalent(left.mediaRefs, right.mediaRefs)
            && left.isTrashed == right.isTrashed
            && left.lastEditedDevice == right.lastEditedDevice
            && left.updatedAt == right.updatedAt
            && left.logicalEntryID == right.logicalEntryID
            && left.revision == right.revision
            && left.markdownBodyDigest == right.markdownBodyDigest
    }

    private static func legacyComparableJSON(_ data: Data) throws -> Data {
        func normalized(_ value: Any) -> Any {
            if let array = value as? [Any] {
                return array.map(normalized)
            }
            guard var dictionary = value as? [String: Any] else {
                return value
            }
            if dictionary["mediaType"] != nil {
                let candidateMappings = [
                    ("legacyLocalIdentifierCandidate", "localIdentifier"),
                    ("legacyAvailabilityStatusCandidate", "availabilityStatus"),
                    ("legacyAvailabilityProgressCandidate", "availabilityProgress"),
                    ("legacyAvailabilityUpdatedAtCandidate", "availabilityUpdatedAt"),
                    ("legacyAvailabilityDetailCandidate", "availabilityDetail"),
                ]
                for (candidateKey, legacyKey) in candidateMappings {
                    if let candidate = dictionary[candidateKey],
                       !(candidate is NSNull) {
                        dictionary[legacyKey] = candidate
                    }
                    dictionary.removeValue(forKey: candidateKey)
                }
                dictionary.removeValue(forKey: "originDeviceID")
                dictionary.removeValue(forKey: "schemaVersion")
            }
            return dictionary.mapValues(normalized)
        }

        let object = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(
            withJSONObject: normalized(object),
            options: [.sortedKeys]
        )
    }

    static var isRequested: Bool {
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_LEGACY_BASELINE_SIDECAR_REPAIR"
        ] == "1"
    }

    static func exitCodeIfRequested() -> Int32? {
        guard isRequested else { return nil }
        var stage = "precondition"
        let environment = ProcessInfo.processInfo.environment
        guard environment["LOCALJOURNAL_BASELINE_REPAIR_BACKUP_CONFIRMED"] == "1",
              let expectedRaw = environment[
                "LOCALJOURNAL_BASELINE_REPAIR_EXPECTED_COUNT"
              ],
              let expectedCount = Int(expectedRaw),
              expectedCount > 0,
              let eventHashesRaw = environment[
                "LOCALJOURNAL_BASELINE_REPAIR_EVENT_HASHES"
              ] else {
            fputs("LOCALJOURNAL_BASELINE_REPAIR_ERROR precondition\n", stderr)
            return 2
        }
        let selectedEventHashes = Set(
            eventHashesRaw.split(separator: ",").map(String.init)
        )
        guard selectedEventHashes.count == expectedCount,
              selectedEventHashes.allSatisfy({ hash in
                hash.count == 64 && hash.unicodeScalars.allSatisfy {
                    CharacterSet(charactersIn: "0123456789abcdef").contains($0)
                }
              }) else {
            fputs("LOCALJOURNAL_BASELINE_REPAIR_ERROR event-selection\n", stderr)
            return 2
        }

        do {
            stage = "root"
            let store = makeDiagnosticJournalStore()
            let branchEventsRoot = store.rootURL
                .appendingPathComponent(".localjournal", isDirectory: true)
                .appendingPathComponent("entry-branches", isDirectory: true)
                .appendingPathComponent("v1", isDirectory: true)
                .appendingPathComponent("events", isDirectory: true)
            let eventDecoder = JSONDecoder()
            eventDecoder.dateDecodingStrategy = .deferredToDate
            var events: [JournalEntryBranchEvent] = []
            stage = "event-read"
            if let enumerator = FileManager.default.enumerator(
                at: branchEventsRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let url as URL in enumerator
                    where url.pathExtension.lowercased() == "json" {
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey])
                    guard values.isRegularFile == true else { continue }
                    events.append(
                        try eventDecoder.decode(
                            JournalEntryBranchEvent.self,
                            from: Data(contentsOf: url, options: .mappedIfSafe)
                        )
                    )
                }
            }
            stage = "event-validate"
            let branches = try JournalEntryBranchGraph.validate(events: events)
            guard branches.conflicts.isEmpty,
                  branches.incompleteOperationIDs.isEmpty else {
                throw JournalRepositoryError.branchHistoryInvalid
            }

            let sidecarDecoder = JSONDecoder()
            sidecarDecoder.dateDecodingStrategy = .iso8601
            var replacements: [Replacement] = []
            for head in branches.heads
                where head.event.projection == nil
                    && selectedEventHashes.contains(head.eventHash) {
                guard case .snapshot(let content) = head.event.payload else {
                    continue
                }
                let parts = content.locator.dateString.split(separator: "-")
                let url = store.rootURL
                    .appendingPathComponent("entries", isDirectory: true)
                    .appendingPathComponent(String(parts[0]), isDirectory: true)
                    .appendingPathComponent(String(parts[1]), isDirectory: true)
                    .appendingPathComponent(content.locator.storageBasename)
                    .appendingPathExtension("json")
                stage = "sidecar-read-\(content.locator.dateString)"
                let actualData = try Data(contentsOf: url, options: .mappedIfSafe)
                guard actualData != content.canonicalSidecarJSON else { continue }
                stage = "sidecar-decode-\(content.locator.dateString)"
                let actual = try sidecarDecoder.decode(
                    JournalSidecar.self,
                    from: actualData
                )
                let authoritative = try sidecarDecoder.decode(
                    JournalSidecar.self,
                    from: content.canonicalSidecarJSON
                )
                // MediaRef retains private, untrusted legacy round-trip
                // candidates. Older baseline encoding made those candidates
                // explicit, so synthesized equality can differ even when every
                // persisted/public journal and media field is identical.
                stage = "semantic-compare-\(content.locator.dateString)"
                let isLegacySchemaUpgradeOnly = try legacyComparableJSON(actualData)
                    == legacyComparableJSON(content.canonicalSidecarJSON)
                guard actual == authoritative
                    || publiclyEquivalent(actual, authoritative)
                    || isLegacySchemaUpgradeOnly else {
                    throw JournalRepositoryError.canonicalDivergence
                }
                replacements.append(
                    Replacement(url: url, data: content.canonicalSidecarJSON)
                )
            }
            guard replacements.count == expectedCount else {
                fputs(
                    "LOCALJOURNAL_BASELINE_REPAIR_ERROR count=\(replacements.count)\n",
                    stderr
                )
                return 3
            }
            stage = "write"
            for replacement in replacements {
                try replacement.data.write(to: replacement.url, options: .atomic)
                guard try Data(contentsOf: replacement.url) == replacement.data else {
                    throw JournalRepositoryError.recoveryRequired
                }
            }
            print("LOCALJOURNAL_BASELINE_REPAIR_OK count=\(replacements.count)")
            return 0
        } catch {
            let nsError = error as NSError
            fputs(
                "LOCALJOURNAL_BASELINE_REPAIR_ERROR stage=\(stage) domain=\(nsError.domain) code=\(nsError.code)\n",
                stderr
            )
            return 4
        }
    }
}
#endif

#if os(iOS)
private enum StartupStateDiagnostic {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_STARTUP_STATE_DIAGNOSTIC"
        ] == "1"
    }

    @MainActor
    static func exitCodeIfRequested(model: JournalAppModel) async -> Int32? {
        guard isRequested else { return nil }
        print("LOCALJOURNAL_STARTUP_STATE_DIAGNOSTIC_BEGIN")
        // Normal launches deliberately prepare the production writer off the
        // first-paint path. Diagnostics, however, promise a settled readiness
        // snapshot rather than the transient state immediately after launch.
        _ = await model.prepareForUserInitiatedWrite()
        print(await model.refreshSelectedICloudBaselineSidecarsForDiagnostic())
        print(model.startupStateDiagnosticReport)
        print(await model.startupICloudBranchAuditDiagnosticReport())
        print("LOCALJOURNAL_STARTUP_STATE_DIAGNOSTIC_END")
        return 0
    }
}
#endif

private enum MobileParityDiagnostic {
    private struct Payload: Codable {
        var ok: Bool
        var bundleIdentifier: String
        var iCloudContainerIdentifier: String
        var isAppICloudContainerRoot: Bool
        var activeEntryCount: Int
        var trashEntryCount: Int
        var bottomTabs: [String]
        var removedBottomTabs: [String]
        var headerMoreActions: [String]
        var browseTabs: [String]
        var selectionActions: [String]
        var creationActions: [String]
        var editorCore: [String]
        var entryMoreActions: [String]
        var entryToolsActions: [String]
        var keyboardToolbarActions: [String]
        var mediaTools: [String]
        var mediaGridActions: [String]
        var mediaPreviewNavigation: [String]
        var settingsActions: [String]
        var trashActions: [String]
        var videoControls: [String]
        var inlineEntryMedia: [String]
    }

    static var isRequested: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        let environment = ProcessInfo.processInfo.environment
        return arguments.contains("--mobile-parity-diagnostic")
            || environment["LOCALJOURNAL_MOBILE_PARITY_DIAGNOSTIC"] == "1"
    }

    static func exitCodeIfRequested() -> Int32? {
        guard isRequested else { return nil }

        do {
            let store = makeDiagnosticJournalStore()
            let activeEntries = try store.loadEntries()
            let trashEntries = try store.loadTrashEntries()
            let payload = Payload(
                ok: true,
                bundleIdentifier: Bundle.main.bundleIdentifier ?? "",
                iCloudContainerIdentifier: JournalStore.iCloudContainerIdentifier,
                isAppICloudContainerRoot: JournalStore.isAppICloudContainerRoot(store.rootURL),
                activeEntryCount: activeEntries.count,
                trashEntryCount: trashEntries.count,
                bottomTabs: [
                    "mobile-tab-on-this-day",
                    "mobile-tab-journals"
                ],
                removedBottomTabs: [
                    "mobile-tab-today",
                    "mobile-tab-more",
                    "mobile-tab-prompts"
                ],
                headerMoreActions: [
                    "mobile-more-all-entries",
                    "mobile-more-on-this-day",
                    "mobile-more-starred",
                    "mobile-more-media-days",
                    "mobile-more-text-only",
                    "mobile-more-trash",
                    "mobile-more-location-history",
                    "mobile-more-settings"
                ],
                browseTabs: [
                    "mobile-browse-tab-list",
                    "mobile-browse-tab-calendar",
                    "mobile-browse-tab-media",
                    "mobile-browse-tab-map"
                ],
                selectionActions: [
                    "mobile-selection-select-all",
                    "mobile-selection-clear-selection",
                    "mobile-selection-move-to-trash",
                    "mobile-selection-restore",
                    "mobile-selection-delete-permanently"
                ],
                creationActions: [
                    "mobile-add-button",
                    "new-entry-date-popover",
                    "new-entry-create-today"
                ],
                editorCore: [
                    "entry-close-button",
                    "entry-title-field",
                    "entry-body-field",
                    "entry-body-markdown",
                    "entry-date-editor-popover",
                    "entry-date-editor-picker",
                    "entry-writing-tools-button",
                ],
                entryMoreActions: [
                    "entry-more-save",
                    "entry-more-copy-markdown",
                    "entry-more-star",
                    "entry-more-share-markdown",
                    "entry-more-entry-tools",
                    "entry-more-media",
                    "entry-more-move-to-trash",
                    "entry-more-restore-entry",
                    "entry-more-delete-permanently"
                ],
                entryToolsActions: [
                    "entry-tools-sheet",
                    "entry-tools-insert-daily-prompt",
                    "entry-tools-insert-recap",
                    "entry-tools-refresh-media"
                ],
                keyboardToolbarActions: [
                    "entry-keyboard-save",
                    "entry-keyboard-done",
                    "entry-keyboard-format-heading",
                    "entry-keyboard-format-bold",
                    "entry-keyboard-format-italic",
                    "entry-keyboard-format-bullet-list",
                    "entry-keyboard-format-checklist"
                ],
                mediaTools: [
                    "entry-media-tools-button",
                    "media-selection-grid",
                    "media-add-other-date-to-entry",
                    "media-remove-shown",
                    "media-restore-selected"
                ],
                mediaGridActions: [
                    "media-grid-show-add-mode",
                    "media-grid-show-manage-mode",
                    "media-grid-added-count",
                    "media-bottom-show-removed"
                ],
                mediaPreviewNavigation: [
                    "media-preview-navigation",
                    "media-preview-previous",
                    "media-preview-next",
                    "media-preview-position",
                    "media-preview-side-previous",
                    "media-preview-side-next",
                    "media-preview-tap-previous",
                    "media-preview-tap-next",
                    "media-preview-back-to-entry",
                    "media-preview-add-to-entry",
                    "media-preview-remove-from-entry",
                    "media-preview-remove-toast",
                    "media-preview-undo-remove"
                ],
                settingsActions: [
                    "settings-product",
                    "settings-done"
                ],
                trashActions: [
                    "mobile-trash-restore-entry",
                    "mobile-trash-delete-permanently",
                    "entry-more-restore-entry",
                    "entry-more-delete-permanently"
                ],
                videoControls: [
                    "video-preview-persistent-controls",
                    "video-preview-speed-segments"
                ],
                inlineEntryMedia: [
                    "entry-body-media-block",
                    "entry-body-media-page-controls",
                    "entry-body-media-prev-page",
                    "entry-body-media-next-page"
                ]
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            if let json = String(data: data, encoding: .utf8) {
                print("LOCALJOURNAL_MOBILE_PARITY_DIAGNOSTIC_BEGIN")
                print(json)
                print("LOCALJOURNAL_MOBILE_PARITY_DIAGNOSTIC_END")
            }
            return 0
        } catch {
            fputs("LOCALJOURNAL_MOBILE_PARITY_DIAGNOSTIC_ERROR \(error)\n", stderr)
            return 2
        }
    }
}

#if os(macOS)
import AppKit

@main
@MainActor
final class LocalJournalApp: NSObject, NSApplicationDelegate {
    private static var retainedDelegate: LocalJournalApp?
    #if LOCALJOURNAL_PHOTOKIT_AUDIT
    private static var photoKitAuditWindow: NSWindow?
    #endif

    // Keep journal/defaults/Photos-adjacent construction behind the first
    // frame, matching the iPhone/iPad launch gate.
    private lazy var model = JournalAppModel()
    private var window: NSWindow?
    private var windowController: NSWindowController?

    #if LOCALJOURNAL_MAC_UI_TEST_HOST
    private static var hasPhotoKitDisableTestCapability: Bool {
        #if UI_TEST_SUPPORT || LOCALJOURNAL_PHOTOKIT_DISABLE_TEST_SUPPORT
        ProcessInfo.processInfo.environment[
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"
        ] == "1"
        #else
        false
        #endif
    }

    private static func enforceMacUITestHostStartupFence() {
        let environment = ProcessInfo.processInfo.environment
        guard Bundle.main.bundleIdentifier
                == DaypostIdentity.bundleIdentifier("LocalJournalMacUITestHost"),
              environment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] == "1",
              Self.hasPhotoKitDisableTestCapability,
              JournalStore.isolatedUITestDocumentsRootURL(
                  environment: environment,
                  defaultDocumentsURL: nil
              ) != nil else {
            fputs("LOCALJOURNAL_MAC_UI_TEST_HOST_REFUSED\n", stderr)
            exit(2)
        }
    }
    #endif

    static func main() {
        #if LOCALJOURNAL_MAC_UI_TEST_HOST
        enforceMacUITestHostStartupFence()
        #endif
        InstalledLaunchPerformanceProbe.shared.start()
        #if LOCALJOURNAL_ICLOUD_AUDIT
        if ICloudAuditDiagnostic.isRequested {
            Task {
                let exitCode = await ICloudAuditDiagnostic.runIfRequested() ?? 2
                exit(exitCode)
            }
            dispatchMain()
        }
        #endif
        #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
        if ProductionV4AuditDiagnostic.isRequested {
            AppDeviceIdentityAdapter.configureCore()
            Task {
                let exitCode = await ProductionV4AuditDiagnostic
                    .runIfRequested() ?? 2
                exit(exitCode)
            }
            dispatchMain()
        }
        #endif
        #if LOCALJOURNAL_PHOTOKIT_AUDIT
        if PhotoKitAuditDiagnostic.isRequested {
            AppDeviceIdentityAdapter.configureCore()
            // The real Photos audit must enter a genuine AppKit lifecycle.
            // Launching the bundle while only pumping libdispatch leaves the
            // process unregistered with LaunchServices/TCC, which can turn an
            // undetermined Photos request into an immediate denial without a
            // consent sheet. This path is compiled only into the dedicated
            // non-shipping audit bundle.
            let auditApp = NSApplication.shared
            auditApp.setActivationPolicy(.regular)
            let auditWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 420, height: 160),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            auditWindow.title = "LocalJournal Photo Audit"
            auditWindow.isReleasedWhenClosed = false
            auditWindow.center()
            auditWindow.makeKeyAndOrderFront(nil)
            photoKitAuditWindow = auditWindow
            // PhotoKit can leave requestAuthorization pending indefinitely if
            // it is invoked before AppKit completes launch registration.
            auditApp.finishLaunching()
            Task {
                auditApp.activate(ignoringOtherApps: true)
                try? await ContinuousClock().sleep(for: .seconds(1))
                let exitCode = await PhotoKitAuditDiagnostic.runIfRequested() ?? 2
                exit(exitCode)
            }
            auditApp.run()
            return
        }
        #endif
        if SyncDiagnostic.isRequested
            || MobileParityDiagnostic.isRequested
            || LegacyBaselineSidecarRepairDiagnostic.isRequested {
            AppDeviceIdentityAdapter.configureCore()
        }
        if let exitCode = LegacyBaselineSidecarRepairDiagnostic
            .exitCodeIfRequested() {
            exit(exitCode)
        }
        if let exitCode = SyncDiagnostic.exitCodeIfRequested() {
            exit(exitCode)
        }
        if let exitCode = MobileParityDiagnostic.exitCodeIfRequested() {
            exit(exitCode)
        }
        let app = NSApplication.shared
        let delegate = LocalJournalApp()
        retainedDelegate = delegate
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        // NSApplication is already connected to WindowServer here. Put the
        // data-independent launch surface on screen before AppKit finishes
        // restoration/menu launch bookkeeping; delegate callbacks below are
        // idempotent fallbacks if the early order is ever rejected.
        delegate.showMainWindowIfNeeded()
        app.finishLaunching()
        app.run()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Present the lightweight, data-independent launch surface as soon as
        // AppKit begins finishing launch. The real model and SwiftUI tree stay
        // deferred, while launch services/menu finalization can continue after
        // the user already has a visible window.
        showMainWindowIfNeeded()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        showMainWindowIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.showMainWindowIfNeeded()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        showMainWindowIfNeeded()
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first(where: FootprintRouter.canImport) else { return }
        FootprintRouter.shared.pendingImport = url
        FootprintRouter.shared.isPresented = true
    }

    @objc private func showTrips(_ sender: Any?) {
        TripsRouter.shared.isPresented = true
    }

    @objc private func showFootprint(_ sender: Any?) {
        FootprintRouter.shared.open()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    private func showMainWindowIfNeeded() {
        let visibleMainWindows = NSApp.windows.filter { window in
            window.isVisible && window.canBecomeMain
        }
        guard visibleMainWindows.isEmpty else { return }
        showMainWindow()
    }

    private func showMainWindow() {
        if let window {
            if window.isMiniaturized {
                window.deminiaturize(nil)
            }
            if !window.isVisible {
                window.center()
            }
            windowController?.showWindow(nil)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let finalStyleMask: NSWindow.StyleMask = [
            .titled,
            .closable,
            .miniaturizable,
            .resizable,
            .fullSizeContentView,
        ]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 780),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("LocalJournalMainWindow")
        window.contentViewController = LocalJournalMacLaunchViewController()
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.center()
        let windowController = NSWindowController(window: window)
        self.windowController = windowController
        self.window = window
        // Commit the first visible frame before paying key-window/focus
        // activation costs. The window becomes key immediately after the
        // measured display, preserving ordinary interaction semantics.
        window.orderFront(nil)
        window.displayIfNeeded()
        InstalledLaunchPerformanceProbe.shared.markFirstFrame()
        window.styleMask = finalStyleMask
        window.title = "Local Journal"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: 920, height: 640)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        installMainMenu()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            AppDeviceIdentityAdapter.configureCore()
            AnalyticsBootstrap.install()
            MediaPlaceholderSyncBootstrap.installIfAvailable()
            AssistantChatSyncBootstrap.startIfAvailable()
            AppJournalPreferences().sanitizeLegacyJournalRootIfNeeded()
            let rootView = ContentView()
                .environment(self.model)
                .task {
                    await self.model.start()
                    InstalledLaunchPerformanceProbe.shared
                        .prepareScenarioIfNeeded(model: self.model)
                    if let exitCode = await InstalledVisualAcceptanceProbe
                        .exitCodeIfPreparationFails(model: self.model) {
                        exit(exitCode)
                    }
                    if let exitCode = await InstalledBusinessBehaviorProbe
                        .exitCodeIfRequested(model: self.model) {
                        exit(exitCode)
                    }
                    InstalledLaunchPerformanceProbe.shared.markInteractive()
                }
            window.contentViewController = NSHostingController(rootView: rootView)
        }
    }

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Daypost", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Daypost", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Daypost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu
        let footprintItem = viewMenu.addItem(
            withTitle: "Footprint", action: #selector(showFootprint(_:)), keyEquivalent: "f"
        )
        footprintItem.keyEquivalentModifierMask = [.command, .option]
        footprintItem.target = self
        let tripsItem = viewMenu.addItem(withTitle: "Trips", action: #selector(showTrips(_:)), keyEquivalent: "t")
        tripsItem.keyEquivalentModifierMask = [.command, .option]
        tripsItem.target = self

        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }
}

private final class LocalJournalMacLaunchViewController: NSViewController {
    override func loadView() {
        let rootView = NSView()
        rootView.wantsLayer = true
        rootView.layer?.backgroundColor = NSColor(
            red: 0.18,
            green: 0.22,
            blue: 0.26,
            alpha: 1
        ).cgColor
        rootView.setAccessibilityLabel("Daypost loading")
        view = rootView
    }
}

#else

@main
struct LocalJournalApp: App {
    /// Home Screen quick actions (upstream's AppDelegate + QuickActionRouter).
    @UIApplicationDelegateAdaptor(AssistantAppDelegate.self) private var assistantDelegate
    init() {
        InstalledLaunchPerformanceProbe.shared.start()
        AppDeviceIdentityAdapter.configureCore()
        // A location event may have relaunched the app; recording must be
        // restored before anything else delays it.
        if #available(iOS 18.0, *) { FootprintRecorder.shared.resumeAfterLaunch() }
        AnalyticsBootstrap.install()
        // A new workout may have launched the app, too.
        Task { @MainActor in FootprintWorkouts.shared.observeIfOn() }
        if let exitCode = SyncDiagnostic.exitCodeIfRequested() {
            exit(exitCode)
        }
        if let exitCode = MobileParityDiagnostic.exitCodeIfRequested() {
            exit(exitCode)
        }
        MediaPlaceholderSyncBootstrap.installIfAvailable()
        AssistantChatSyncBootstrap.startIfAvailable()
    }

    var body: some Scene {
        WindowGroup {
            #if LOCALJOURNAL_PRODUCTION_V4_AUDIT
            if ProductionV4AuditDiagnostic.isRequested {
                Color(red: 0.18, green: 0.22, blue: 0.26)
                    .ignoresSafeArea()
                    .task {
                        // The physical device may lock or move the scene out
                        // of the foreground while iCloud converges. Keep this
                        // explicit audit independent of SwiftUI view-task
                        // cancellation so its own bounded deadlines remain
                        // authoritative.
                        let audit = Task.detached(priority: .userInitiated) {
                            await ProductionV4AuditDiagnostic
                                .runIfRequested() ?? 2
                        }
                        let exitCode = await audit.value
                        exit(exitCode)
                    }
            } else {
                LocalJournalIOSLaunchGate(launchMode: Self.launchMode)
            }
            #elseif LOCALJOURNAL_PHOTOKIT_AUDIT
            if PhotoKitAuditDiagnostic.isRequested {
                Color(red: 0.18, green: 0.22, blue: 0.26)
                    .ignoresSafeArea()
                    .task {
                        let exitCode = await PhotoKitAuditDiagnostic
                            .runIfRequested() ?? 2
                        exit(exitCode)
                    }
            } else {
                LocalJournalIOSLaunchGate(launchMode: Self.launchMode)
            }
            #elseif LOCALJOURNAL_ICLOUD_AUDIT
            if ICloudAuditDiagnostic.isRequested {
                Color(red: 0.18, green: 0.22, blue: 0.26)
                    .ignoresSafeArea()
                    .task {
                        let exitCode = await ICloudAuditDiagnostic
                            .runIfRequested() ?? 2
                        exit(exitCode)
                    }
            } else {
                LocalJournalIOSLaunchGate(launchMode: Self.launchMode)
            }
            #else
            LocalJournalIOSLaunchGate(launchMode: Self.launchMode)
            #endif
        }
    }

    private static var launchMode: LocalJournalIOSLaunchMode {
        #if UI_TEST_SUPPORT
        if isUITestVideoPreviewLaunch {
            return .videoPreview(uiTestVideoRefs)
        }
        if isUITestEntryMediaPagingLaunch {
            return .entryMediaPaging(uiTestEntryMediaRefs)
        }
        if isUITestEntryMediaAspectsLaunch {
            return .entryMediaAspects(uiTestEntryMediaAspectRefs)
        }
        if isUITestMediaGridLaunch {
            return .mediaGrid(uiTestMediaGridRefs)
        }
        #endif
        return .main
    }

    #if UI_TEST_SUPPORT
    private static var isUITestVideoPreviewLaunch: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_VIDEO_PREVIEW"] == "1"
    }

    private static var isUITestEntryMediaPagingLaunch: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ENTRY_MEDIA_PAGING"] == "1"
    }

    private static var isUITestEntryMediaAspectsLaunch: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ENTRY_MEDIA_ASPECTS"] == "1"
    }

    private static var isUITestMediaGridLaunch: Bool {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_MEDIA_GRID"] == "1"
    }

    private static var uiTestVideoRefs: [MediaRef] {
        [
            MediaRef(
                globalKey: "ui-test-video-preview",
                creationDate: Date(timeIntervalSince1970: 1_782_633_600),
                mediaType: .video,
                duration: 84,
                filename: "ui-test-video-preview.mov",
                pixelWidth: 1080,
                pixelHeight: 1920,
                availabilityStatus: .unavailable,
                availabilityDetail: "UI test video preview fixture"
            ),
            MediaRef(
                globalKey: "ui-test-photo-preview",
                creationDate: Date(timeIntervalSince1970: 1_782_633_660),
                mediaType: .photo,
                filename: "ui-test-photo-preview.heic",
                pixelWidth: 3024,
                pixelHeight: 4032,
                availabilityStatus: .unavailable,
                availabilityDetail: "UI test photo preview fixture"
            )
        ]
    }

    private static var uiTestEntryMediaRefs: [MediaRef] {
        (0..<65).map { index in
            MediaRef(
                globalKey: "ui-test-entry-media-\(index)",
                creationDate: Date(timeIntervalSince1970: 1_782_633_600 + Double(index * 60)),
                mediaType: index.isMultiple(of: 5) ? .video : .photo,
                duration: index.isMultiple(of: 5) ? 18 : nil,
                filename: String(format: "ui-test-entry-media-%02d.%@", index, index.isMultiple(of: 5) ? "mov" : "heic"),
                pixelWidth: index.isMultiple(of: 3) ? 3024 : 4284,
                pixelHeight: index.isMultiple(of: 3) ? 4032 : 5712,
                availabilityStatus: .unavailable,
                availabilityDetail: "UI test entry media paging fixture"
            )
        }
    }

    private static var uiTestEntryMediaAspectRefs: [MediaRef] {
        [
            (key: "portrait", width: 1_320, height: 2_868),
            (key: "near-square", width: 1_320, height: 1_355),
            (key: "landscape", width: 5_712, height: 4_284)
        ].enumerated().map { index, fixture in
            MediaRef(
                globalKey: "ui-test-entry-aspect-\(fixture.key)",
                creationDate: Date(timeIntervalSince1970: 1_783_689_600 + Double(index * 60)),
                mediaType: .photo,
                filename: "ui-test-entry-aspect-\(fixture.key).png",
                pixelWidth: fixture.width,
                pixelHeight: fixture.height,
                availabilityStatus: .localOriginal,
                availabilityDetail: "UI test entry media aspect-ratio fixture"
            )
        }
    }

    private static var uiTestMediaGridRefs: [MediaRef] {
        (0..<6).map { index in
            MediaRef(
                globalKey: "ui-test-media-grid-\(index)",
                creationDate: Date(timeIntervalSince1970: 1_782_633_600 + Double(index * 90)),
                mediaType: index.isMultiple(of: 4) ? .video : .photo,
                duration: index.isMultiple(of: 4) ? 21 : nil,
                filename: String(format: "ui-test-media-grid-%02d.%@", index, index.isMultiple(of: 4) ? "mov" : "heic"),
                pixelWidth: index.isMultiple(of: 2) ? 3024 : 4284,
                pixelHeight: index.isMultiple(of: 2) ? 4032 : 5712,
                availabilityStatus: .localOriginal,
                availabilityDetail: "UI test media grid fixture"
            )
        }
    }
    #endif
}

private enum LocalJournalIOSLaunchMode {
    case main
    #if UI_TEST_SUPPORT
    case videoPreview([MediaRef])
    case entryMediaPaging([MediaRef])
    case entryMediaAspects([MediaRef])
    case mediaGrid([MediaRef])
    #endif
}

private struct LocalJournalIOSLaunchGate: View {
    var launchMode: LocalJournalIOSLaunchMode
    @State private var shouldStartApp = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if !shouldStartApp {
                LocalJournalLaunchShell()
                    .transition(.opacity)
            }

            if shouldStartApp {
                LocalJournalStartedIOSRoot(launchMode: launchMode)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.16), value: shouldStartApp)
        // Face ID lock (OpenMinis's app lock), off unless turned on.
        .overlay { DaypostLockOverlay() }
        .onChange(of: scenePhase) { _, phase in DaypostLock.shared.scenePhaseChanged(phase) }
        .task {
            // Paint a real first frame before JournalAppModel touches iCloud,
            // defaults, or Photos-adjacent state.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            shouldStartApp = true
        }
    }
}

private struct LocalJournalStartedIOSRoot: View {
    var launchMode: LocalJournalIOSLaunchMode
    @State private var model = JournalAppModel()

    var body: some View {
        Group {
            switch launchMode {
            case .main:
                ContentView()
                    .task {
                        await model.start()
                        if let exitCode = await StartupStateDiagnostic
                            .exitCodeIfRequested(model: model) {
                            exit(exitCode)
                        }
                        InstalledLaunchPerformanceProbe.shared
                            .prepareScenarioIfNeeded(model: model)
                        if let exitCode = await InstalledVisualAcceptanceProbe
                            .exitCodeIfPreparationFails(model: model) {
                            exit(exitCode)
                        }
                        if let exitCode = await InstalledBusinessBehaviorProbe
                            .exitCodeIfRequested(model: model) {
                            exit(exitCode)
                        }
                        InstalledLaunchPerformanceProbe.shared.markInteractive()
                    }
                    .task {
                        // Photos consent is first-run onboarding, not an iCloud
                        // completion step. Run it beside model startup after
                        // the launch shell has already painted.
                        await model.requestInitialPhotoPermissionIfNeeded()
                    }
            #if UI_TEST_SUPPORT
            case .videoPreview(let refs):
                if let firstRef = refs.first {
                    MediaPreviewView(
                        ref: firstRef,
                        previewRefsOverride: refs
                    )
                }
            case .entryMediaPaging(let refs):
                UITestEntryMediaPagingHost(refs: refs)
            case .entryMediaAspects(let refs):
                UITestEntryMediaAspectHost(refs: refs)
            case .mediaGrid(let refs):
                UITestMediaGridHost(refs: refs)
            #endif
            }
        }
        .environment(model)
        .preferredColorScheme(.light)
    }
}

private struct LocalJournalLaunchShell: View {
    var body: some View {
        ZStack(alignment: .bottom) {
            Color(red: 0.18, green: 0.22, blue: 0.26)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Circle()
                        .fill(.white.opacity(0.92))
                        .frame(width: 52, height: 52)
                        .overlay {
                            Image(systemName: "book.closed")
                                .font(.system(size: 25, weight: .semibold))
                                .foregroundStyle(Color(red: 0.18, green: 0.22, blue: 0.26))
                        }
                    Spacer()
                    Circle()
                        .fill(Color(red: 0.94, green: 0.34, blue: 0.38))
                        .frame(width: 48, height: 48)
                        .overlay {
                            Text("D")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                }
                .padding(.horizontal, 28)
                .padding(.top, 78)

                Text("Daypost")
                    .font(.system(size: 40, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 28)
                    .padding(.top, 22)

                Text("Loading your journal")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.62))
                    .padding(.horizontal, 28)

                Spacer(minLength: 0)
            }

            RoundedRectangle(cornerRadius: 34, style: .continuous)
                .fill(.white)
                .frame(height: 170)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 12) {
                        Capsule()
                            .fill(Color.black.opacity(0.12))
                            .frame(width: 84, height: 9)
                        Capsule()
                            .fill(Color.black.opacity(0.08))
                            .frame(width: 64, height: 9)
                    }
                    .padding(.top, 34)
                    .padding(.horizontal, 30)
                }
                .ignoresSafeArea(edges: .bottom)
        }
        .accessibilityLabel("Daypost loading")
        .onAppear {
            InstalledLaunchPerformanceProbe.shared.markFirstFrame()
        }
    }
}

#if UI_TEST_SUPPORT
private struct UITestEntryMediaPagingHost: View {
    var refs: [MediaRef]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Entry Media Paging")
                    .font(.title2.weight(.semibold))
                EntryBodyMediaBlock(
                    refs: refs,
                    allowsEditing: true,
                    onPreview: { _ in },
                    onRemove: { _ in }
                )
            }
            .padding(20)
        }
    }
}

private struct UITestEntryMediaAspectHost: View {
    var refs: [MediaRef]
    @State private var lastRemovedKey = "No removal"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Entry Media Aspect Ratios")
                    .font(.title2.weight(.semibold))
                EntryBodyMediaBlock(
                    refs: refs,
                    allowsEditing: true,
                    onPreview: { _ in },
                    onRemove: { ref in
                        lastRemovedKey = ref.stableKey
                    },
                    thumbnailOverrideForTesting: { ref in
                        AnyView(UITestEntryMediaAspectThumbnail(ref: ref))
                    }
                )
                Text(lastRemovedKey)
                    .font(.caption.monospaced())
                    .accessibilityIdentifier("entry-body-media-last-removed")
            }
            .padding(20)
        }
    }
}

private struct UITestEntryMediaAspectThumbnail: View {
    var ref: MediaRef

    var body: some View {
        Image(uiImage: fixtureImage)
            .resizable()
            .scaledToFill()
            .accessibilityHidden(true)
    }

    private var fixtureImage: UIImage {
        let sourceWidth = max(CGFloat(ref.pixelWidth ?? 1), 1)
        let sourceHeight = max(CGFloat(ref.pixelHeight ?? 1), 1)
        let scale = min(240 / max(sourceWidth, sourceHeight), 1)
        let size = CGSize(
            width: max(sourceWidth * scale, 1),
            height: max(sourceHeight * scale, 1)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let color: UIColor
            if sourceWidth > sourceHeight {
                color = .systemBlue
            } else if sourceWidth < sourceHeight * 0.75 {
                color = .systemOrange
            } else {
                color = .systemGreen
            }
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.setStrokeColor(UIColor.white.withAlphaComponent(0.72).cgColor)
            context.cgContext.setLineWidth(8)
            context.cgContext.move(to: .zero)
            context.cgContext.addLine(to: CGPoint(x: size.width, y: size.height))
            context.cgContext.strokePath()
        }
    }
}

private struct UITestMediaGridHost: View {
    enum Mode {
        case add
        case manage
    }

    var refs: [MediaRef]
    @State private var mode: Mode = .add
    @State private var selected: Set<String> = []
    @State private var hidden: Set<String> = []
    @State private var addedCount = 0
    @State private var sourceDate = Date(timeIntervalSince1970: 1_782_633_600)
    private let entryDate = Date(timeIntervalSince1970: 1_782_720_000)

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Button("Show Add Mode") {
                    mode = .add
                    selected.removeAll()
                    sourceDate = Date(timeIntervalSince1970: 1_782_633_600)
                }
                .accessibilityIdentifier("media-grid-show-add-mode")

                Button("Show Manage Mode") {
                    mode = .manage
                    selected.removeAll()
                    sourceDate = entryDate
                }
                .accessibilityIdentifier("media-grid-show-manage-mode")

                Spacer()

                Text("Added \(addedCount)")
                    .font(.callout.weight(.semibold))
                    .accessibilityIdentifier("media-grid-added-count")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            MediaSelectionGridView(
                sourceDate: $sourceDate,
                entryDate: mode == .manage ? sourceDate : entryDate,
                refs: refs,
                removedRefs: refs.filter { hidden.contains($0.stableKey) },
                totalMediaCount: refs.count,
                selected: selected,
                hidden: hidden,
                canManageEntryMedia: mode == .manage,
                isEntryMutationEnabled: true,
                isDoneEnabled: true,
                isLoading: false,
                refreshSummary: "UI test fixture",
                permissionState: .authorized,
                missingRefs: mode == .manage
                    ? Array(refs.prefix(1)).filter {
                        !hidden.contains($0.stableKey)
                    }
                    : [],
                onPreview: { _ in },
                onToggleSelected: { ref in
                    if selected.contains(ref.stableKey) {
                        selected.remove(ref.stableKey)
                    } else {
                        selected.insert(ref.stableKey)
                    }
                },
                onSelectAll: { refs in
                    selected.formUnion(refs.map(\.stableKey))
                },
                onClearSelected: { refs in
                    selected.subtract(refs.map(\.stableKey))
                },
                onHide: { ref in
                    hidden.insert(ref.stableKey)
                },
                onHideShown: { refs in
                    hidden.formUnion(refs.map(\.stableKey))
                },
                onUnhide: { ref in
                    hidden.remove(ref.stableKey)
                },
                onUnhideShown: { refs in
                    hidden.subtract(refs.map(\.stableKey))
                },
                onAddSelectedToEntry: { refs in
                    addedCount += refs.count
                    selected.removeAll()
                },
                onRefresh: {},
                onJumpToEntryDate: {
                    sourceDate = entryDate
                    mode = .manage
                },
                onJumpToToday: {},
                onDone: {}
            )
        }
    }
}
#endif

#endif
