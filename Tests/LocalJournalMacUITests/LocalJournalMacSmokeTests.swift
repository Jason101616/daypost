import AppKit
import XCTest

final class LocalJournalMacSmokeTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
        addUIInterruptionMonitor(withDescription: "Documents access") { interruption in
            MainActor.assumeIsolated {
                let allow = interruption.buttons["Allow"].firstMatch
                guard allow.exists else { return false }
                allow.click()
                return true
            }
        }
    }

    @MainActor
    func testLaunchUsesIsolatedRootAndShowsEditorChrome() async throws {
        let (app, isolatedHome) = try launchIsolatedApp()
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let windowAppeared = try await waitForExistence(of: app.windows.firstMatch, timeout: 8)
        XCTAssertTrue(windowAppeared)

        let newEntryAppeared = try await waitForExistence(of: app.buttons["entry-new-button"], timeout: 8)
        XCTAssertTrue(newEntryAppeared)

        let folderChooserVisible = app.staticTexts["Choose Journal Folder"].exists
        XCTAssertFalse(folderChooserVisible)
    }

    @MainActor
    func testUnsavedNewEntryMoveToTrashRebindsCanonicalTarget() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(
            in: app,
            expectsEditable: true
        )
        XCTAssertTrue(editorReady)

        // Keep synthetic keystrokes independent of the user's active input
        // source. Latin letters can remain in a live CJK composition and make
        // an otherwise successful write look missing to Accessibility.
        let uniqueTitleSuffix = String(
            UInt64.random(in: 1_000_000_000...9_999_999_999)
        )
        let requestedEntryTitle = uniqueTitleSuffix
        let title = app.textFields["entry-title-field"].firstMatch
        title.click()
        title.typeText(requestedEntryTitle)
        let titleAccepted = try await waitForValue(
            of: title,
            containing: uniqueTitleSuffix,
            timeout: 4
        )
        XCTAssertTrue(titleAccepted)
        guard let entryTitle = title.value as? String,
              entryTitle.contains(uniqueTitleSuffix) else {
            XCTFail("The editor did not retain the unique title suffix")
            return
        }
        let body = app.textViews["entry-body-field"].firstMatch
        body.click()
        body.typeText("314159265358979323846264338327")

        let more = menuButton(
            in: app,
            identifier: "entry-more-button",
            fallbackLabel: "More"
        )
        let moreExists = try await waitForExistence(of: more, timeout: 4)
        XCTAssertTrue(moreExists)
        more.click()
        let move = menuButton(
            in: app,
            identifier: "entry-more-move-to-trash",
            fallbackLabel: "Move to Trash"
        )
        let moveExists = try await waitForExistence(of: move, timeout: 4)
        XCTAssertTrue(moveExists)
        XCTAssertTrue(move.isEnabled)
        move.click()

        let confirm = app.sheets.firstMatch.buttons["Move to Trash"].firstMatch
        let confirmExists = try await waitForExistence(of: confirm, timeout: 4)
        XCTAssertTrue(confirmExists)
        confirm.click()

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(12))
        repeat {
            if (title.value as? String) != entryTitle { break }
            try await Task<Never, Never>.sleep(for: .milliseconds(100))
        } while clock.now < deadline
        if (title.value as? String) == entryTitle {
            let saveState = app.staticTexts["entry-save-state"].firstMatch
            let status = saveState.exists
                ? ((saveState.value as? String).flatMap { value in
                    value.isEmpty ? nil : value
                } ?? saveState.label)
                : "Unavailable"
            XCTFail(
                "Trash did not replace the newly canonicalized editor target; model status: \(status)"
            )
        }

        let close = app.buttons["mac-entry-close-button"].firstMatch
        let closeExists = try await waitForExistence(of: close, timeout: 4)
        XCTAssertTrue(closeExists)
        close.click()
        let trash = app.buttons["mac-rail-trash"].firstMatch
        let trashExists = try await waitForExistence(of: trash, timeout: 4)
        XCTAssertTrue(trashExists)
        trash.click()
        let trashedEntry = try await timelineEntry(
            titled: entryTitle,
            in: app,
            timeout: 8
        )
        XCTAssertNotNil(trashedEntry)
    }

    @MainActor
    func testReadOnlyCloudWriterStillProtectsTextLocallyAndExplainsAttention() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY": "1"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let title = app.textFields["entry-title-field"].firstMatch
        let titleAppeared = try await waitForExistence(of: title, timeout: 8)
        XCTAssertTrue(titleAppeared)
        title.click()
        title.typeText("Protected while iCloud waits")
        let protectedBody = app.textViews["entry-body-field"].firstMatch
        protectedBody.click()
        protectedBody.typeText("A local draft remains editable while iCloud waits.")

        let localSave = app.staticTexts["entry-save-state"].firstMatch
        let clock = ContinuousClock()
        let localSaveDeadline = clock.now.advanced(by: .seconds(6))
        var locallyProtected = false
        repeat {
            locallyProtected = localSave.label
                .localizedCaseInsensitiveContains("waiting for iCloud")
                || ((localSave.value as? String)?
                    .localizedCaseInsensitiveContains("waiting for iCloud")
                    == true)
            if locallyProtected { break }
            try await Task.sleep(for: .milliseconds(100))
        } while clock.now < localSaveDeadline
        XCTAssertTrue(
            locallyProtected,
            "Expected local-only save status, got label=\(localSave.label) value=\(String(describing: localSave.value))"
        )

        let more = menuButton(
            in: app,
            identifier: "entry-more-button",
            fallbackLabel: "More"
        )
        let moreAppeared = try await waitForExistence(of: more, timeout: 4)
        XCTAssertTrue(moreAppeared)
        more.click()

        let entryTools = menuButton(
            in: app,
            identifier: "entry-more-entry-tools",
            fallbackLabel: "Entry Tools"
        )
        let star = menuButton(
            in: app,
            identifier: "entry-more-star",
            fallbackLabel: "Star Entry"
        )
        let media = menuButton(
            in: app,
            identifier: "entry-more-media",
            fallbackLabel: "Media"
        )
        let entryToolsAppeared = try await waitForExistence(of: entryTools, timeout: 4)
        let starAppeared = try await waitForExistence(of: star, timeout: 4)
        let mediaAppeared = try await waitForExistence(of: media, timeout: 4)
        XCTAssertTrue(entryToolsAppeared)
        XCTAssertTrue(starAppeared)
        XCTAssertTrue(mediaAppeared)
        XCTAssertTrue(entryTools.isEnabled)
        XCTAssertFalse(star.isEnabled)
        XCTAssertFalse(media.isEnabled)

        entryTools.click()
        let refreshMedia = menuButton(
            in: app,
            identifier: "entry-tools-refresh-media",
            fallbackLabel: "Refresh"
        )
        let refreshMediaAppeared = try await waitForExistence(
            of: refreshMedia,
            timeout: 4
        )
        XCTAssertTrue(refreshMediaAppeared)
        XCTAssertFalse(refreshMedia.isEnabled)

        let recap = menuButton(
            in: app,
            identifier: "entry-tools-insert-recap",
            fallbackLabel: "Recap"
        )
        let recapAppeared = try await waitForExistence(of: recap, timeout: 4)
        XCTAssertTrue(recapAppeared)
        XCTAssertTrue(recap.isEnabled)
        recap.click()
        let recapInserted = try await waitForValue(
            of: app.textViews["entry-body-field"].firstMatch,
            containing: "## Best moments",
            timeout: 6
        )
        XCTAssertTrue(recapInserted)

        let writingTools = menuButton(
            in: app,
            identifier: "entry-writing-tools-button",
            fallbackLabel: "Writing tools"
        )
        let writingToolsAppeared = try await waitForExistence(
            of: writingTools,
            timeout: 4
        )
        XCTAssertTrue(writingToolsAppeared)
        XCTAssertTrue(writingTools.isEnabled)
        writingTools.click()
        let quote = menuButton(
            in: app,
            identifier: "entry-writing-tools-quote",
            fallbackLabel: "Quote"
        )
        let quoteAppeared = try await waitForExistence(of: quote, timeout: 4)
        XCTAssertTrue(quoteAppeared)
        XCTAssertTrue(quote.isEnabled)
        quote.click()
        let quoteInserted = try await waitForValue(
            of: app.textViews["entry-body-field"].firstMatch,
            containing: "> Quote",
            timeout: 6
        )
        XCTAssertTrue(quoteInserted)

        let notice = app.descendants(matching: .any)[
            "journal-attention-notice"
        ].firstMatch
        let noticeAppeared = try await waitForExistence(
            of: notice,
            timeout: 8
        )
        XCTAssertTrue(noticeAppeared)

        let review = app.buttons["journal-attention-review"].firstMatch
        let reviewAppeared = try await waitForExistence(
            of: review,
            timeout: 4
        )
        XCTAssertTrue(reviewAppeared)
        review.click()

        let productSettings = app.descendants(matching: .any)[
            "settings-product"
        ].firstMatch
        let productSettingsAppeared = try await waitForExistence(
            of: productSettings,
            timeout: 8
        )
        XCTAssertTrue(productSettingsAppeared)
        XCTAssertTrue(app.staticTexts["iCloud Sync"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Try Again"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Prepare This Device"].firstMatch.exists)
        XCTAssertFalse(app.buttons["Activate Safe Writing"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Editing Safety"].firstMatch.exists)
    }

    @MainActor
    func testCleanDraftBecomingDirtyDuringRootCloseDrainSurvivesAndCanSave() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
                "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE": "1",
                "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT": "1",
                "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT_MS": "10000",
                "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_HELD_ADMISSION_DELAY_MS": "8000"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(
            in: app,
            expectsEditable: true
        )
        XCTAssertTrue(editorReady)

        let stamp = String(UUID().uuidString.prefix(8))
        let persistedTitle = "Drain race \(stamp)"
        let originalBody = "Saved before the close began."
        // Digits keep this exact-value assertion independent of the host's
        // currently selected Latin or Pinyin input source.
        let drainingSuffix = " 917204."
        let title = app.textFields["entry-title-field"].firstMatch
        let body = app.textViews["entry-body-field"].firstMatch
        title.click()
        title.typeText(persistedTitle)
        body.click()
        body.typeText(originalBody)

        let more = menuButton(
            in: app,
            identifier: "entry-more-button",
            fallbackLabel: "More"
        )
        more.click()
        var save = menuButton(
            in: app,
            identifier: "entry-more-save",
            fallbackLabel: "Save"
        )
        let saveAppeared = try await waitForExistence(of: save, timeout: 4)
        XCTAssertTrue(saveAppeared)
        save.click()
        let saveState = app.descendants(matching: .any)[
            "ui-test-editor-save-state"
        ].firstMatch
        let initialSaveCompleted = try await waitForValue(
            of: saveState,
            containing: "Saved",
            timeout: 12
        )
        XCTAssertTrue(initialSaveCompleted)
        let savedTitle = title.value as? String ?? ""
        let savedBody = body.value as? String ?? ""
        XCTAssertFalse(savedTitle.isEmpty)
        XCTAssertFalse(savedBody.isEmpty)

        let generation = app.staticTexts[
            "ui-test-root-session-generation"
        ].firstMatch
        let forceClose = app.buttons[
            "ui-test-force-root-close-timeout"
        ].firstMatch
        let generationAppeared = try await waitForExistence(
            of: generation,
            timeout: 4
        )
        XCTAssertTrue(generationAppeared)
        let forceCloseAppeared = try await waitForExistence(
            of: forceClose,
            timeout: 4
        )
        XCTAssertTrue(forceCloseAppeared)
        let generationBeforeClose = (generation.value as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? generation.label
        XCTAssertFalse(generationBeforeClose.isEmpty)
        forceClose.click()

        let clock = ContinuousClock()
        let fenceDeadline = clock.now.advanced(by: .seconds(2))
        repeat {
            let observedGeneration = (generation.value as? String).flatMap {
                $0.isEmpty ? nil : $0
            } ?? generation.label
            if generation.exists, observedGeneration != generationBeforeClose {
                break
            }
            try await Task<Never, Never>.sleep(for: .milliseconds(20))
        } while clock.now < fenceDeadline
        let fencedGeneration = (generation.value as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? generation.label
        XCTAssertNotEqual(fencedGeneration, generationBeforeClose)

        body.click()
        body.typeText(drainingSuffix)
        let drainingDraftAccepted = try await waitForValue(
            of: body,
            containing: drainingSuffix,
            timeout: 2
        )
        XCTAssertTrue(drainingDraftAccepted)
        let drainingDraftMarkedUnsaved = try await waitForValue(
            of: saveState,
            containing: "Unsaved changes",
            timeout: 2
        )
        XCTAssertTrue(drainingDraftMarkedUnsaved)

        let closeDeadline = clock.now.advanced(by: .seconds(12))
        repeat {
            let observedGeneration = (generation.value as? String).flatMap {
                $0.isEmpty ? nil : $0
            } ?? generation.label
            if generation.exists, observedGeneration == generationBeforeClose {
                break
            }
            try await Task<Never, Never>.sleep(for: .milliseconds(50))
        } while clock.now < closeDeadline

        let generationAfterClose = (generation.value as? String).flatMap {
            $0.isEmpty ? nil : $0
        } ?? generation.label
        XCTAssertEqual(generationAfterClose, generationBeforeClose)
        XCTAssertEqual(title.value as? String, savedTitle)
        XCTAssertEqual(body.value as? String, savedBody + drainingSuffix)
        more.click()
        save = menuButton(
            in: app,
            identifier: "entry-more-save",
            fallbackLabel: "Save"
        )
        let saveReappeared = try await waitForExistence(of: save, timeout: 4)
        XCTAssertTrue(saveReappeared)
        XCTAssertTrue(save.isEnabled)
        save.click()
        let drainingDraftSaved = try await waitForValue(
            of: saveState,
            containing: "Saved",
            timeout: 12
        )
        XCTAssertTrue(drainingDraftSaved)
    }

    @MainActor
    func testReturnMovesFromTitleAndInsertsBodyNewline() async throws {
        let (app, isolatedHome) = try launchIsolatedApp()
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let title = app.textFields["entry-title-field"].firstMatch
        let titleAppeared = try await waitForExistence(of: title, timeout: 8)
        XCTAssertTrue(titleAppeared)
        title.click()
        title.typeText("Return regression")
        title.typeKey(.return, modifierFlags: [])

        let body = app.textViews["entry-body-field"].firstMatch
        let bodyAppeared = try await waitForExistence(of: body, timeout: 4)
        XCTAssertTrue(bodyAppeared)
        body.typeText("First line")
        body.typeKey(.return, modifierFlags: [])
        body.typeText("Second line")

        XCTAssertEqual(body.value as? String, "First line\nSecond line")
    }

    @MainActor
    func testCloseEntryReturnsToAllEntriesOverview() async throws {
        let (app, isolatedHome) = try launchIsolatedApp()
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let close = app.buttons["mac-entry-close-button"].firstMatch
        let closeAppeared = try await waitForExistence(
            of: close,
            timeout: 8
        )
        XCTAssertTrue(closeAppeared)
        close.click()

        let overview = app.descendants(matching: .any)[
            "mac-all-entries-overview"
        ].firstMatch
        let overviewAppeared = try await waitForExistence(
            of: overview,
            timeout: 8
        )
        XCTAssertTrue(overviewAppeared)
        XCTAssertFalse(app.buttons["entry-new-button"].exists)
    }

    @MainActor
    func testMacRailAllEntriesKeepsUnsavedEditorMounted() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(
            in: app,
            expectsEditable: true
        )
        XCTAssertTrue(editorReady)
        let title = app.textFields["entry-title-field"].firstMatch
        let dirtyTitle = "Dirty rail navigation \(UUID().uuidString.prefix(8))"
        title.click()
        title.typeText(dirtyTitle)

        let allEntries = app.buttons["mac-rail-all-entries"].firstMatch
        let allEntriesAppeared = try await waitForExistence(
            of: allEntries,
            timeout: 4
        )
        XCTAssertTrue(allEntriesAppeared)
        allEntries.click()

        XCTAssertTrue(title.exists)
        XCTAssertEqual(title.value as? String, dirtyTitle)
        XCTAssertFalse(
            app.descendants(matching: .any)["mac-all-entries-overview"]
                .firstMatch.exists
        )
    }

    @MainActor
    func testMacRailHidesEmptyOnThisDayAndKeepsEmptyTrashInOverview() async throws {
        let (app, isolatedHome) = try launchIsolatedApp()
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let close = app.buttons["mac-entry-close-button"].firstMatch
        let closeAppeared = try await waitForExistence(of: close, timeout: 8)
        XCTAssertTrue(closeAppeared)
        close.click()

        let overview = app.descendants(matching: .any)[
            "mac-all-entries-overview"
        ].firstMatch
        let overviewAppeared = try await waitForExistence(
            of: overview,
            timeout: 8
        )
        XCTAssertTrue(overviewAppeared)
        XCTAssertFalse(app.buttons["mac-rail-on-this-day"].exists)

        let trash = app.buttons["mac-rail-trash"].firstMatch
        let trashAppeared = try await waitForExistence(of: trash, timeout: 6)
        XCTAssertTrue(trashAppeared)
        trash.click()

        let emptyTrashAppeared = try await waitForExistence(
            of: app.staticTexts["Trash is empty"].firstMatch,
            timeout: 8
        )
        XCTAssertTrue(emptyTrashAppeared)
        XCTAssertTrue(overview.exists)
        XCTAssertFalse(app.textFields["entry-title-field"].exists)
    }

    @MainActor
    func testMacRailOnThisDayOpensExactSeededMemory() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_ON_THIS_DAY": "1"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let close = app.buttons["mac-entry-close-button"].firstMatch
        let closeAppeared = try await waitForExistence(of: close, timeout: 8)
        XCTAssertTrue(closeAppeared)
        close.click()

        let memories = app.buttons["mac-rail-on-this-day"].firstMatch
        let memoriesAppeared = try await waitForExistence(
            of: memories,
            timeout: 10
        )
        XCTAssertTrue(memoriesAppeared)
        memories.click()

        let detailClose = app.buttons["mac-entry-close-button"].firstMatch
        let detailCloseAppeared = try await waitForExistence(
            of: detailClose,
            timeout: 8
        )
        XCTAssertTrue(detailCloseAppeared)

        let exactMemoryDetail = app.buttons
            .matching(
                NSPredicate(
                    format: "label CONTAINS %@ AND label CONTAINS %@",
                    "Prior year menu memory",
                    "Opened from the header On This Day menu."
                )
            )
            .firstMatch
        let exactMemoryDetailAppeared = try await waitForExistence(
            of: exactMemoryDetail,
            timeout: 8
        )
        XCTAssertTrue(exactMemoryDetailAppeared)
    }

    @MainActor
    func testTrashContextPreviewOpensExactEntry() async throws {
        let (app, isolatedHome) = try launchIsolatedApp(
            additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
            ]
        )
        defer { cleanUpIsolatedApp(app, home: isolatedHome) }

        let editorReady = try await waitForEditorState(in: app, expectsEditable: true)
        XCTAssertTrue(editorReady)

        let close = app.buttons["mac-entry-close-button"].firstMatch
        let closeAppeared = try await waitForExistence(of: close, timeout: 8)
        XCTAssertTrue(closeAppeared)
        close.click()
        try await showAllEntries(in: app)

        let firstTitle = "Media filter visible"
        let expectedTitle = "Media filter hidden text"
        try await moveTimelineEntryToTrash(
            title: firstTitle,
            returnToAllEntries: true,
            in: app
        )
        try await moveTimelineEntryToTrash(
            title: expectedTitle,
            returnToAllEntries: false,
            in: app
        )

        guard let firstTrashRow = try await timelineEntry(
            titled: firstTitle,
            in: app,
            timeout: 8
        ), let expectedTrashRow = try await timelineEntry(
            titled: expectedTitle,
            in: app,
            timeout: 8
        ) else {
            XCTFail("Expected both exact entries in Trash")
            return
        }
        XCTAssertTrue(firstTrashRow.exists)
        XCTAssertTrue(expectedTrashRow.exists)

        expectedTrashRow.rightClick()
        let preview = contextMenuItem(labeled: "Preview", in: app)
        let previewAppeared = try await waitForExistence(of: preview, timeout: 4)
        XCTAssertTrue(previewAppeared)
        clickCenter(of: preview)

        let titleField = app.textFields["entry-title-field"].firstMatch
        let titleFieldAppeared = try await waitForExistence(
            of: titleField,
            timeout: 8
        )
        XCTAssertTrue(titleFieldAppeared)
        XCTAssertEqual(titleField.value as? String, expectedTitle)
        XCTAssertFalse(titleField.isEnabled)
    }

    /// The real Documents directory can be managed by CloudDocs. File
    /// Provider is allowed to rematerialize a newly created directory there,
    /// which correctly trips the production descriptor-identity fence but
    /// makes a task-owned UI fixture nondeterministic. Give each launch an
    /// exact token-bound temporary Documents namespace while leaving HOME
    /// untouched so XCTest Accessibility keeps its normal system identity.
    @MainActor
    private func launchIsolatedApp(
        additionalEnvironment: [String: String] = [:]
    ) throws -> (app: XCUIApplication, home: URL) {
        let temporaryRoot = URL(
            fileURLWithPath: "/private/tmp/LocalJournalMacUITests",
            isDirectory: true
        )
            .standardizedFileURL
        try FileManager.default.createDirectory(
            at: temporaryRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let rootValues = try temporaryRoot.resourceValues(
            forKeys: [.isDirectoryKey, .isSymbolicLinkKey]
        )
        guard rootValues.isDirectory == true,
              rootValues.isSymbolicLink != true else {
            throw NSError(
                domain: "LocalJournalMacUITests",
                code: 5,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Dedicated Mac UI fixture base is not a regular directory"
                ]
            )
        }
        let ownershipToken = UUID()
        let home = temporaryRoot
            .appendingPathComponent(
                "LocalJournalMacUITestDocuments-"
                    + ownershipToken.uuidString.lowercased(),
                isDirectory: true
            )
            .standardizedFileURL
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true
        )

        let app = XCUIApplication()
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] =
            ownershipToken.uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DOCUMENTS_ROOT"] = home.path
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        for (key, value) in additionalEnvironment {
            app.launchEnvironment[key] = value
        }
        app.launch()
        try keepMainWindowInsideVisibleScreen(app)
        return (app, home)
    }

    /// XCTest can relaunch the stable development-signed host at the last
    /// WindowServer placement even though the app itself opts out of state
    /// restoration. On a portrait display that may leave the editor toolbar
    /// beyond the right edge, making otherwise enabled controls unhittable.
    /// Reposition only the task-owned UI-test window; normal app launches keep
    /// their existing placement behavior.
    @MainActor
    private func keepMainWindowInsideVisibleScreen(
        _ app: XCUIApplication
    ) throws {
        let window = app.windows.firstMatch
        guard window.waitForExistence(timeout: 8) else {
            throw NSError(
                domain: "LocalJournalMacUITests",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Main window did not appear"
                ]
            )
        }
        guard let screen = NSScreen.main else {
            throw NSError(
                domain: "LocalJournalMacUITests",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Main screen is unavailable"
                ]
            )
        }

        let margin: CGFloat = 12
        let screenFrame = screen.frame
        let initialFrame = window.frame
        let minimumX = screenFrame.minX + margin
        let maximumX = screenFrame.maxX - margin - initialFrame.width
        guard maximumX >= minimumX else {
            throw NSError(
                domain: "LocalJournalMacUITests",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Main window is wider than the visible test screen"
                ]
            )
        }

        let targetX = min(max(initialFrame.minX, minimumX), maximumX)
        let horizontalOffset = targetX - initialFrame.minX
        if abs(horizontalOffset) > 0.5 {
            app.activate()
            let titleBar = window.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.02)
            )
            titleBar.press(
                forDuration: 0.1,
                thenDragTo: titleBar.withOffset(
                    CGVector(dx: horizontalOffset, dy: 0)
                )
            )
        }

        let finalFrame = window.frame
        guard finalFrame.minX >= minimumX - 1,
              finalFrame.maxX <= screenFrame.maxX - margin + 1 else {
            throw NSError(
                domain: "LocalJournalMacUITests",
                code: 4,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Main window remains outside the visible test screen: \(finalFrame)"
                ]
            )
        }
    }

    @MainActor
    private func cleanUpIsolatedApp(_ app: XCUIApplication, home: URL) {
        app.terminate()
        let normalizedHome = home.standardizedFileURL
        let temporaryRoot = URL(
            fileURLWithPath: "/private/tmp/LocalJournalMacUITests",
            isDirectory: true
        )
            .standardizedFileURL
        guard normalizedHome.deletingLastPathComponent() == temporaryRoot,
              normalizedHome.lastPathComponent.hasPrefix(
                  "LocalJournalMacUITestDocuments-"
              ) else {
            XCTFail("Refusing to clean an unexpected Mac UI test sandbox")
            return
        }
        try? FileManager.default.removeItem(at: normalizedHome)
    }

    @MainActor
    private func waitForEditorState(
        in app: XCUIApplication,
        expectsEditable: Bool,
        timeout: TimeInterval = 30
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))
        let title = app.textFields["entry-title-field"].firstMatch
        let loading = app.staticTexts["Loading Entries"].firstMatch
        let attention = app.descendants(matching: .any)[
            "journal-attention-notice"
        ].firstMatch

        repeat {
            let isReady = expectsEditable
                ? title.exists && title.isEnabled
                : attention.exists && !loading.exists
            if isReady { return true }

            // macOS presents protected-folder consent outside the app's
            // accessibility tree. A harmless title-bar click gives XCTest's
            // interruption monitor an interaction to handle the Allow button.
            let window = app.windows.firstMatch
            if window.exists {
                window.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01)
                ).click()
            }
            try await Task<Never, Never>.sleep(for: .milliseconds(150))
        } while clock.now < deadline

        return expectsEditable
            ? title.exists && title.isEnabled
            : attention.exists && !loading.exists
    }

    @MainActor
    private func waitForExistence(
        of element: XCUIElement,
        expected: Bool = true,
        timeout: TimeInterval
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))

        repeat {
            if element.exists == expected {
                return true
            }
            try await Task<Never, Never>.sleep(for: .milliseconds(100))
        } while clock.now < deadline

        return element.exists == expected
    }

    @MainActor
    private func waitForValue(
        of element: XCUIElement,
        containing expected: String,
        timeout: TimeInterval
    ) async throws -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))

        repeat {
            if element.label.contains(expected)
                || (element.value as? String)?.contains(expected) == true {
                return true
            }
            try await Task<Never, Never>.sleep(for: .milliseconds(100))
        } while clock.now < deadline

        return element.label.contains(expected)
            || (element.value as? String)?.contains(expected) == true
    }

    @MainActor
    private func moveTimelineEntryToTrash(
        title: String,
        returnToAllEntries: Bool,
        in app: XCUIApplication
    ) async throws {
        guard let rowTitle = try await timelineEntry(
            titled: title,
            in: app,
            timeout: 8
        ) else {
            XCTFail("Expected \(title) in All Entries")
            return
        }
        rowTitle.rightClick()

        let move = contextMenuItem(labeled: "Move to Trash", in: app)
        let moveAppeared = try await waitForExistence(of: move, timeout: 4)
        XCTAssertTrue(moveAppeared)
        XCTAssertTrue(move.isEnabled)
        clickCenter(of: move)

        // The menu action starts a repository mutation in an unstructured UI
        // task, which XCTest's idle detector cannot observe. Wait for the
        // active row to leave the Timeline before navigating to Trash; clicking
        // the rail immediately can race the mutation's own destination update.
        let activeRowRemoved = try await waitForExistence(
            of: rowTitle,
            expected: false,
            timeout: 8
        )
        if !activeRowRemoved {
            let statusProbe = app.descendants(matching: .any)[
                "mac-ui-test-status-message"
            ].firstMatch
            let status = statusProbe.exists
                ? ((statusProbe.value as? String).flatMap { value in
                    value.isEmpty ? nil : value
                } ?? statusProbe.label)
                : "Unavailable"
            XCTFail("Move to Trash did not commit; model status: \(status)")
        }

        let trash = app.buttons["mac-rail-trash"].firstMatch
        let trashAppeared = try await waitForExistence(of: trash, timeout: 4)
        XCTAssertTrue(trashAppeared)
        trash.click()

        let trashedRow = try await timelineEntry(
            titled: title,
            in: app,
            timeout: 8
        )
        XCTAssertNotNil(trashedRow)
        if returnToAllEntries {
            try await showAllEntries(in: app)
        }
    }

    @MainActor
    private func showAllEntries(in app: XCUIApplication) async throws {
        let allEntries = app.buttons["mac-rail-all-entries"].firstMatch
        let allEntriesAppeared = try await waitForExistence(
            of: allEntries,
            timeout: 6
        )
        XCTAssertTrue(allEntriesAppeared)
        allEntries.click()
    }

    @MainActor
    private func timelineEntry(
        titled title: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) async throws -> XCUIElement? {
        let staticText = app.staticTexts[title].firstMatch
        let containingButton = app.buttons
            .matching(NSPredicate(format: "label CONTAINS %@", title))
            .firstMatch
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(timeout))

        repeat {
            if staticText.exists { return staticText }
            if containingButton.exists { return containingButton }
            try await Task<Never, Never>.sleep(for: .milliseconds(100))
        } while clock.now < deadline

        if staticText.exists { return staticText }
        if containingButton.exists { return containingButton }
        return nil
    }

    @MainActor
    private func menuButton(
        in app: XCUIApplication,
        identifier: String,
        fallbackLabel: String
    ) -> XCUIElement {
        let identified = app.descendants(matching: .any)[identifier].firstMatch
        if identified.exists {
            return identified
        }
        return app.buttons[fallbackLabel].firstMatch
    }

    @MainActor
    private func contextMenuItem(
        labeled label: String,
        in app: XCUIApplication
    ) -> XCUIElement {
        let menuItem = app.menuItems[label].firstMatch
        if menuItem.exists {
            return menuItem
        }
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", label))
            .firstMatch
    }

    @MainActor
    private func clickCenter(of element: XCUIElement) {
        element.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        ).click()
    }
}
