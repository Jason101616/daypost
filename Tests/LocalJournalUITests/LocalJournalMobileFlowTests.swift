import XCTest
import UIKit

final class LocalJournalMobileFlowTests: XCTestCase {
    private var journalRootSuffix: String!
    private var journalRootOwnershipToken: String!

    override func setUpWithError() throws {
        continueAfterFailure = false
        journalRootSuffix = UUID().uuidString
        journalRootOwnershipToken = UUID().uuidString
    }

    override func tearDownWithError() throws {
        journalRootSuffix = nil
        journalRootOwnershipToken = nil
    }

    @MainActor
    func testCreateEntryFromMobileAddButtonReturnsToDenseList() throws {
        let app = launchApp()
        let title = "Mobile flow \(Int(Date().timeIntervalSince1970))"
        let creationWindowStart = Date()

        createTodayFromMobileAdd(in: app)

        let dateButton = app.buttons["entry-date-button"]
        XCTAssertTrue(dateButton.waitForExistence(timeout: 8))
        let creationWindowEnd = Date()
        let expectedHeaderTimes = expectedHeaderCreationTimes(
            from: creationWindowStart,
            through: creationWindowEnd
        )
        let headerDeadline = Date().addingTimeInterval(8)
        var headerValue = try XCTUnwrap(dateButton.value as? String)
        while !expectedHeaderTimes.contains(where: headerValue.hasSuffix),
              Date() < headerDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            headerValue = try XCTUnwrap(dateButton.value as? String)
        }
        XCTAssertTrue(
            expectedHeaderTimes.contains(where: headerValue.hasSuffix),
            "Entry header did not show its real creation minute: \(headerValue)"
        )

        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Choose Journal Folder"].exists)
        XCTAssertFalse(app.buttons["Choose Journal Folder"].exists)
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)

        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 4))
        bodyField.tap()
        typeTextAndWaitForExactValue(
            "Created from the iPhone flow.",
            in: bodyField
        )

        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 16))
        let rowCreatedTime = app.staticTexts["mobile-entry-created-time"]
        XCTAssertTrue(rowCreatedTime.waitForExistence(timeout: 4))
        XCTAssertTrue(
            expectedRowCreationTimes(
                from: creationWindowStart,
                through: creationWindowEnd
            ).contains(rowCreatedTime.label),
            "Timeline row did not show its real creation minute: \(rowCreatedTime.label)"
        )
    }

    @MainActor
    func testMobileEditorDoneSavesAndReturnsToList() throws {
        let app = launchApp()
        let title = "Done return \(Int(Date().timeIntervalSince1970))"

        createTodayFromMobileAdd(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)

        if app.buttons["entry-keyboard-done"].waitForExistence(timeout: 4) {
            app.buttons["entry-keyboard-done"].tap()
        }
        let done = app.buttons["entry-close-button"]
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        XCTAssertEqual(done.label, "Done")
        XCTAssertGreaterThan(done.frame.midX, app.frame.midX)
        done.tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 16))
    }

    @MainActor
    func testMobileEditorPullDownAtTopSavesAndReturns() throws {
        let app = launchApp()
        let title = "Pull return \(Int(Date().timeIntervalSince1970))"

        createTodayFromMobileAdd(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        if app.buttons["entry-keyboard-done"].waitForExistence(timeout: 4) {
            app.buttons["entry-keyboard-done"].tap()
        }

        let scroll = app.scrollViews["entry-story-scroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 4))
        let start = scroll.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.20)
        )
        let end = scroll.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72)
        )
        start.press(
            forDuration: 0.08,
            thenDragTo: end,
            withVelocity: .fast,
            thenHoldForDuration: 0
        )

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 16))
    }

    @MainActor
    func testMobileEditorDoneRevealsMountedTimelineBeforeSaveCompletes() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS": "2500"
        ])
        let title = "Media filter visible"
        let delayedSuffix = " Delayed close keeps the Timeline visible."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(delayedSuffix, in: bodyField)
        dismissEditorKeyboardIfNeeded(in: app)

        let underlyingHeader = identifiedElement("mobile-header-title", in: app)

        let closeButton = app.buttons["entry-close-button"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4))
        closeButton.tap()

        RunLoop.current.run(until: Date().addingTimeInterval(0.55))
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "editor-dismissal-background"
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let luminance = averageTimelineHeaderLuminance(in: screenshot) else {
            XCTFail("Could not inspect the Timeline exposed during dismissal.")
            return
        }
        XCTAssertLessThan(
            luminance,
            0.55,
            "Moving the editor exposed a light opaque host instead of the "
                + "mounted dark Timeline (luminance: \(luminance))."
        )
        XCTAssertTrue(
            closeButton.exists,
            "The delayed save should keep the editor presentation mounted during this assertion."
        )
        XCTAssertTrue(closeButton.waitForNonExistence(timeout: 8))
        XCTAssertTrue(underlyingHeader.waitForExistence(timeout: 4))
        XCTAssertTrue(
            waitForHittableInViewport(
                underlyingHeader,
                app: app,
                timeout: 4
            ),
            "The Timeline must become accessible and interactive after the editor unmounts."
        )
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
    }

    @MainActor
    func testMobileEditorDoneWithKeyboardUpFullyLeavesScreenWhileSaveIsPending() throws {
        // Issue #2: tapping Done while the keyboard was up slid the editor by
        // the keyboard-shortened viewport height, so a pending save left the
        // editor header and placeholders stacked under the Timeline.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS": "2500"
        ])
        let title = "Media filter visible"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(" Done with the keyboard up.", in: bodyField)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))

        let closeButton = app.buttons["entry-close-button"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4))
        closeButton.tap()

        RunLoop.current.run(until: Date().addingTimeInterval(0.9))
        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "editor-dismissal-with-keyboard"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(
            closeButton.exists,
            "The delayed save should keep the editor mounted during this assertion."
        )
        XCTAssertGreaterThanOrEqual(
            closeButton.frame.minY,
            app.frame.maxY,
            "The closing editor must leave the screen entirely instead of "
                + "stopping at the keyboard-shortened height."
        )
        XCTAssertTrue(closeButton.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
    }

    @MainActor
    func testMobileBodyKeepsSameLineLayoutWhenSwitchingToEdit() throws {
        // Issue #6: entering Edit must not change body typography. Reading and
        // editing the same multi-paragraph text should occupy the same frame.
        let app = launchApp()
        let title = "Typography \(UUID().uuidString.prefix(8))"
        let body = "Morning walk along the Seine with coffee before the museum opened.\n"
            + "A single line break keeps this line on its own row.\n\n"
            + "Second paragraph after a blank line, about lunch near the Louvre and the long queue.\n\n"
            + "Third paragraph about the evening train back to the hotel and a late dinner nearby.\n\n"
            + "Fourth paragraph: the bakery on the corner had the best croissants of the trip.\n"
            + "Fifth line closes the entry."
        createEntry(title: title, body: body, in: app)
        openEntryFromList(title: title, in: app)

        let titleField = app.textFields["entry-title-field"]
        let rendered = renderedBody(in: app)
        XCTAssertTrue(rendered.waitForExistence(timeout: 8))
        XCTAssertTrue(titleField.waitForExistence(timeout: 4))
        let readingFrame = rendered.frame
        // Measure against the title, which scrolls with the body when the
        // keyboard appears, so only typography changes show up.
        let readingOffset = readingFrame.minY - titleField.frame.minY
        rendered.tap()

        let editable = editableBodyField(in: app)
        XCTAssertTrue(editable.waitForExistence(timeout: 4))
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let editingFrame = editable.frame
        let editingOffset = editingFrame.minY - titleField.frame.minY
        XCTAssertEqual(
            editingOffset,
            readingOffset,
            accuracy: 2,
            "Body text moved relative to the title when entering Edit."
        )
        XCTAssertEqual(
            editingFrame.height,
            readingFrame.height,
            accuracy: 3,
            "Line spacing changed when entering Edit (reading \(readingFrame.height) pt, "
                + "editing \(editingFrame.height) pt)."
        )
    }

    @MainActor
    func testJournalSafetyIconAnswersWhetherDeletingTheAppLosesWriting() throws {
        // Issues #1 and #4: the icon tells the state apart; the status page is
        // a short title, plus one line and an action only when needed.
        let cases: [(state: String, level: String, title: String, retry: Bool)] = [
            ("protected", "protected", "Backed up", false),
            ("syncing", "syncing", "Syncing", false),
            ("uploadFailed", "localOnly", "Not backed up", true)
        ]
        for expected in cases {
            let app = launchApp(additionalEnvironment: [
                "LOCALJOURNAL_UI_TEST_JOURNAL_SAFETY": expected.state
            ])
            let headerButton = app.buttons["mobile-sync-status-button"]
            XCTAssertTrue(headerButton.waitForExistence(timeout: 8))
            XCTAssertEqual(headerButton.label, expected.title)
            XCTAssertTrue(
                waitForJournalSafety(expected.level, identifier: "mobile-sync-status-button", in: app, timeout: 4)
            )
            headerButton.tap()
            let title = app.staticTexts["journal-safety-title"]
            XCTAssertTrue(title.waitForExistence(timeout: 4))
            XCTAssertEqual(title.label, expected.title)
            XCTAssertEqual(app.buttons["journal-safety-retry-button"].exists, expected.retry)
            app.buttons["Done"].firstMatch.tap()
            XCTAssertTrue(title.waitForNonExistence(timeout: 4))

            createTodayFromMobileAdd(in: app)
            XCTAssertTrue(
                waitForJournalSafety(expected.level, identifier: "entry-sync-status-button", in: app, timeout: 6),
                "The editor must show the same safety state as the list."
            )
            app.terminate()
        }
    }

    @MainActor
    func testMultipleJournalsKeepEntriesSeparateAndDeleteSafely() throws {
        // Issue #8: create a journal, write into each, switch between them,
        // pick a journal for a new entry, and delete with clear consequences.
        let app = launchApp()
        let stamp = UUID().uuidString.prefix(6)
        let tripName = "Coast \(stamp)"
        let tripTitle = "Louvre day \(stamp)"
        let dailyTitle = "Daily note \(stamp)"
        let pickedTitle = "Picked trip \(stamp)"

        openJournalsManager(in: app)
        app.buttons["journals-new-button"].tap()
        attachScreenshot(named: "journals-new-alert", in: app)
        let nameField = app.alerts.textFields.firstMatch
        XCTAssertTrue(nameField.waitForExistence(timeout: 6))
        nameField.tap()
        nameField.typeText(tripName)
        app.alerts.buttons["Create"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[tripName].waitForExistence(timeout: 8))
        let safetyIcons = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "journals-safety-")
        )
        XCTAssertEqual(safetyIcons.count, 2, "Each journal needs its own safety status.")
        app.buttons["journals-done-button"].tap()

        selectJournal(tripName, in: app)
        XCTAssertTrue(waitForLabel(tripName, in: app.staticTexts["mobile-header-title"], timeout: 6))
        createEntry(title: tripTitle, body: "Written in the trip journal.", in: app)
        XCTAssertTrue(
            app.staticTexts.matching(identifier: "mobile-entry-journal-name")
                .matching(NSPredicate(format: "label == %@", tripName)).firstMatch.exists
        )

        selectJournal("Journal", in: app)
        XCTAssertTrue(app.staticTexts[tripTitle].waitForNonExistence(timeout: 6))
        createEntry(title: dailyTitle, body: "Written in the default journal.", in: app)

        selectJournal(tripName, in: app)
        XCTAssertTrue(app.staticTexts[tripTitle].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts[dailyTitle].exists)

        selectJournal("All Journals", in: app)
        XCTAssertTrue(app.staticTexts[tripTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[dailyTitle].exists)

        // From All Journals, + asks which journal to write in.
        let addButton = app.buttons["mobile-add-button"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 8))
        addButton.tap()
        // The sheet container's identifier overrides child identifiers, so
        // find the picker by its label, as Create Today is found.
        let picker = app.buttons
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Write in"))
            .firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        picker.tap()
        let tripChoice = app.buttons[tripName].firstMatch
        XCTAssertTrue(tripChoice.waitForExistence(timeout: 4))
        tripChoice.tap()
        XCTAssertTrue(
            picker.waitForLabelContaining(tripName, timeout: 4),
            "The New Entry sheet did not switch to the picked journal."
        )
        app.buttons["Create Today"].firstMatch.tap()
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(pickedTitle, in: titleField)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(addButton.waitForExistence(timeout: 8))
        selectJournal(tripName, in: app)
        XCTAssertTrue(app.staticTexts[pickedTitle].waitForExistence(timeout: 8))

        // Deleting explains the consequence and moves entries to Trash.
        openJournalsManager(in: app)
        let tripActions = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "journals-actions-", tripName)
        ).firstMatch
        XCTAssertTrue(tripActions.waitForExistence(timeout: 4))
        tripActions.tap()
        let deleteButton = app.buttons["Delete…"].firstMatch
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 4))
        deleteButton.tap()
        let consequence = NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Trash", "restore")
        XCTAssertTrue(app.staticTexts.containing(consequence).firstMatch.waitForExistence(timeout: 4))
        app.buttons["Delete Journal and Its Entries"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[tripName].waitForNonExistence(timeout: 8))
        app.buttons["journals-done-button"].tap()

        XCTAssertTrue(app.staticTexts[dailyTitle].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts[tripTitle].exists)
        openMobileMoreMenu(in: app)
        app.buttons["mobile-more-trash"].tap()
        XCTAssertTrue(app.staticTexts[tripTitle].waitForExistence(timeout: 8))
    }

    @MainActor
    func testMobileCopyMarkdownShowsVisibleConfirmation() throws {
        // Audit: Copy Markdown only wrote a status string that iPhone never
        // shows, so the tap looked like it did nothing.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        openEntryFromList(title: "Media filter hidden text", in: app)

        app.buttons["entry-more-button"].tap()
        let copy = app.buttons["entry-more-copy-markdown"].exists
            ? app.buttons["entry-more-copy-markdown"]
            : app.buttons["Copy Markdown"]
        XCTAssertTrue(copy.waitForExistence(timeout: 4))
        copy.tap()

        let notice = app.staticTexts["app-user-notice"]
        XCTAssertTrue(
            notice.waitForExistence(timeout: 4),
            "Copy Markdown gave no visible confirmation"
        )
        XCTAssertEqual(notice.label, "Copied Markdown")
    }

    @MainActor
    func testMobileCreatingJournalWithoutNameExplainsWhy() throws {
        // Audit: an empty name silently closed the alert.
        let app = launchApp()
        openJournalsManager(in: app)
        app.buttons["journals-new-button"].tap()
        XCTAssertTrue(app.alerts.textFields.firstMatch.waitForExistence(timeout: 6))
        app.alerts.buttons["Create"].firstMatch.tap()

        XCTAssertTrue(
            app.staticTexts["A journal needs a name"].waitForExistence(timeout: 4),
            "Creating a journal without a name must say why nothing happened"
        )
    }

    @MainActor
    func testMobileNewEntryFromOnThisDayClosesBackToJournalsTab() throws {
        // Creating an entry from On This Day lands back on the Journal tab.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY": "1"
        ])
        openMobileMoreMenu(in: app)
        let memories = app.buttons["mobile-more-on-this-day"]
        XCTAssertTrue(memories.waitForExistence(timeout: 8))
        memories.tap()
        XCTAssertTrue(
            app.staticTexts["Prior year menu memory"].waitForExistence(timeout: 12)
        )

        createTodayFromMobileAdd(in: app)
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))

        let journalsTab = app.buttons["mobile-tab-journals"]
        XCTAssertTrue(journalsTab.waitForExistence(timeout: 4))
        expectation(
            for: NSPredicate(format: "isSelected == true"),
            evaluatedWith: journalsTab
        )
        waitForExpectations(timeout: 6)
    }

    @MainActor
    func testOnThisDayIncludesEntriesWrittenToday() throws {
        // On This Day matches every entry on today's month and day, so an
        // entry written today must show up there, not an empty state.
        let app = launchApp()
        let title = "Today only \(UUID().uuidString.prefix(8))"
        createEntry(title: title, body: "Written today.", in: app)

        openMobileMoreMenu(in: app)
        let memories = app.buttons["mobile-more-on-this-day"]
        XCTAssertTrue(memories.waitForExistence(timeout: 8))
        memories.tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["No memories from this day yet"].exists)

        app.buttons["mobile-tab-journals"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
    }

    @MainActor
    func testMobileEditorIntermediatePresentationRendersTimelinePixels() throws {
        var app = launchApp()
        let title = "Presentation pixels \(UUID().uuidString.prefix(8))"

        createEntry(title: title, body: "Visual presentation regression.", in: app)
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_EDITOR_PRESENTATION_OFFSET_POINTS": "360"
        ])
        openEntryFromList(title: title, in: app)
        RunLoop.current.run(until: Date().addingTimeInterval(0.55))

        let screenshot = app.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "editor-intermediate-presentation"
        attachment.lifetime = .keepAlways
        add(attachment)

        guard let luminance = averageTimelineHeaderLuminance(in: screenshot) else {
            XCTFail("Could not inspect the exposed Timeline pixels.")
            return
        }
        XCTAssertLessThan(
            luminance,
            0.55,
            "The intermediate editor presentation exposed a light opaque host "
                + "instead of the mounted dark Timeline (luminance: \(luminance))."
        )
    }

    @MainActor
    func testMobileEditorPullDownAwayFromTopDoesNotClose() throws {
        let app = launchApp()
        let title = "Pull guard \(Int(Date().timeIntervalSince1970))"
        let longBody = (1...60)
            .map { "Line \($0): scrolling must remain inside the entry." }
            .joined(separator: "\n")

        createEntry(title: title, body: longBody, in: app)
        openEntryFromList(title: title, in: app)
        let scroll = app.scrollViews["entry-story-scroll"]
        XCTAssertTrue(scroll.waitForExistence(timeout: 4))
        scroll.swipeUp(velocity: .fast)
        scroll.swipeUp(velocity: .fast)

        let start = scroll.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.28)
        )
        let end = scroll.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.70)
        )
        start.press(
            forDuration: 0.08,
            thenDragTo: end,
            withVelocity: .fast,
            thenHoldForDuration: 0
        )

        XCTAssertTrue(app.buttons["entry-close-button"].waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
    }

    @MainActor
    func testMobileAddMediaShortcutOpensLargeMediaSheet() throws {
        let app = launchApp()

        createTodayFromMobileAdd(in: app)

        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["Choose Journal Folder"].exists)
        openMediaTools(in: app)

        XCTAssertTrue(identifiedElement("media-selection-grid", in: app).waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)

        app.buttons["media-tools-done"].tap()

        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
    }

    @MainActor
    func testMobileEditorMoreMenuExposesManagementActions() throws {
        let app = launchApp()
        let title = "Editor more \(Int(Date().timeIntervalSince1970))"

        createEntry(title: title, body: "The editor More menu should expose the same core management actions as Mac.", in: app)
        openEntryFromList(title: title, in: app)

        let moreButton = app.buttons["entry-more-button"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 8))
        moreButton.tap()

        XCTAssertTrue(app.buttons["entry-more-save"].waitForExistence(timeout: 4) || app.buttons["Save"].exists)
        XCTAssertTrue(app.buttons["entry-more-share-markdown"].exists || app.buttons["Share Markdown"].exists)
        XCTAssertTrue(app.buttons["entry-more-copy-markdown"].exists || app.buttons["Copy Markdown"].exists)
        XCTAssertTrue(app.buttons["entry-more-star"].exists || app.buttons["Star Entry"].exists)
        XCTAssertTrue(app.buttons["entry-more-entry-tools"].exists || app.buttons["Entry Tools"].exists)
        XCTAssertTrue(app.buttons["entry-more-media"].exists || app.buttons["Media"].exists)
        XCTAssertTrue(app.buttons["entry-more-move-to-trash"].exists || app.buttons["Move to Trash"].exists)

        let entryToolsButton = app.buttons["entry-more-entry-tools"].exists
            ? app.buttons["entry-more-entry-tools"]
            : app.buttons["Entry Tools"]
        entryToolsButton.tap()
        XCTAssertTrue(identifiedElement("entry-tools-sheet", in: app).waitForExistence(timeout: 6) || app.staticTexts["Entry Tools"].waitForExistence(timeout: 6))
    }

    @MainActor
    func testMobileEditorMoreCopyFormattingAndSaveHaveObservableResults() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_SYSTEM_ACTION_PROBE": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Menu result \(Int(Date().timeIntervalSince1970))"
        let body = "Menu actions must change observable state."

        createEntry(title: title, body: body, in: app)
        openEntryFromList(title: title, in: app)

        app.buttons["entry-more-button"].tap()
        let copy = app.buttons["entry-more-copy-markdown"].exists
            ? app.buttons["entry-more-copy-markdown"]
            : app.buttons["Copy Markdown"]
        XCTAssertTrue(copy.waitForExistence(timeout: 4))
        copy.tap()

        let copyProbe = app.staticTexts["ui-test-copied-markdown"]
        XCTAssertTrue(copyProbe.waitForExistence(timeout: 4))
        XCTAssertEqual(copyProbe.label, "# \(title)\n\n\(body)")

        app.buttons["entry-more-button"].tap()
        let markdownMenu = app.buttons["entry-writing-tools-button"].exists
            ? app.buttons["entry-writing-tools-button"]
            : app.buttons["Insert Markdown"]
        XCTAssertTrue(markdownMenu.waitForExistence(timeout: 4))
        XCTAssertTrue(markdownMenu.isEnabled)
        markdownMenu.tap()
        let quote = app.buttons["entry-writing-tools-quote"].exists
            ? app.buttons["entry-writing-tools-quote"]
            : app.buttons["Quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 4))
        quote.tap()
        XCTAssertTrue(entryBodyContains("> Quote", in: app, timeout: 6))

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-more-button"].tap()
        let save = app.buttons["entry-more-save"].exists
            ? app.buttons["entry-more-save"]
            : app.buttons["Save"]
        XCTAssertTrue(save.waitForExistence(timeout: 4))
        save.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))

        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains("> Quote", in: app, timeout: 6))
    }

    @MainActor
    func testMobileEditorMoreStarAndShareActionsAreExecutable() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1",
            "LOCALJOURNAL_UI_TEST_OTHER_ENTRY_TITLE": "Media filter hidden text"
        ])
        let title = "Media filter hidden text"

        openEntryFromList(title: title, in: app)

        app.buttons["entry-more-button"].tap()
        let star = app.buttons["entry-more-star"].exists
            ? app.buttons["entry-more-star"]
            : app.buttons["Star Entry"]
        XCTAssertTrue(star.waitForExistence(timeout: 4))
        XCTAssertTrue(star.isEnabled)
        star.tap()

        app.buttons["entry-more-button"].tap()
        let unstar = app.buttons["entry-more-star"].exists
            ? app.buttons["entry-more-star"]
            : app.buttons["Unstar Entry"]
        XCTAssertTrue(unstar.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForLabel("Unstar Entry", in: unstar, timeout: 8))

        let share = app.buttons["entry-more-share-markdown"].exists
            ? app.buttons["entry-more-share-markdown"]
            : app.buttons["Share Markdown"]
        XCTAssertTrue(share.waitForExistence(timeout: 4))
        share.tap()
        let activityList = identifiedElement("ActivityListView", in: app)
        XCTAssertTrue(
            activityList.waitForExistence(timeout: 8),
            "Share Markdown did not present the system activity sheet"
        )
        let shareCopy = app.cells["Copy"]
        XCTAssertTrue(
            shareCopy.waitForExistence(timeout: 4),
            "The presented activity sheet did not expose its Copy action"
        )
        shareCopy.tap()
        XCTAssertTrue(activityList.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testMobileEditorMenuDisablesDirtyMetadataButKeepsTextTools() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter hidden text"

        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(" Unsaved text.", in: bodyField)
        dismissEditorKeyboardIfNeeded(in: app)

        app.buttons["entry-more-button"].tap()
        XCTAssertFalse(app.buttons["entry-more-star"].isEnabled)
        XCTAssertFalse(app.buttons["entry-more-media"].isEnabled)
        XCTAssertTrue(app.buttons["entry-more-entry-tools"].isEnabled)
        XCTAssertTrue(app.buttons["entry-writing-tools-button"].isEnabled)
        XCTAssertTrue(app.buttons["entry-more-move-to-trash"].isEnabled)
    }

    @MainActor
    func testMobileKeyboardToolbarExposesSaveDoneAndFormatting() throws {
        let app = launchApp()

        createTodayFromMobileAdd(in: app)

        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 8))
        bodyField.tap()
        bodyField.typeText("Keyboard toolbar parity")

        XCTAssertTrue(app.buttons["entry-keyboard-save"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["entry-keyboard-done"].exists)
        XCTAssertTrue(app.buttons["entry-keyboard-format-heading"].exists)
        XCTAssertTrue(app.buttons["entry-keyboard-format-bold"].exists)
        XCTAssertTrue(app.buttons["entry-keyboard-format-italic"].exists)
        XCTAssertTrue(app.buttons["entry-keyboard-format-bullet-list"].exists)
        XCTAssertTrue(app.buttons["entry-keyboard-format-checklist"].exists)

        app.buttons["entry-keyboard-save"].tap()
        app.buttons["entry-keyboard-done"].tap()

        XCTAssertTrue(app.buttons["entry-close-button"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testMobileFooterWritingToolsMenuExposesFormattingActions() throws {
        let app = launchApp()

        createTodayFromMobileAdd(in: app)

        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 8))
        bodyField.tap()
        bodyField.typeText("Footer writing tools")
        if app.buttons["entry-keyboard-done"].waitForExistence(timeout: 4) {
            app.buttons["entry-keyboard-done"].tap()
        }

        let moreButton = app.buttons["entry-more-button"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 6))
        moreButton.tap()
        let writingTools = app.buttons["entry-writing-tools-button"].exists
            ? app.buttons["entry-writing-tools-button"]
            : app.buttons["Formatting"]
        XCTAssertTrue(writingTools.waitForExistence(timeout: 6))
        writingTools.tap()

        XCTAssertTrue(
            firstExistingButton(
                identifiers: ["entry-writing-tools-heading", "Heading"],
                labelContains: "Heading",
                in: app,
                timeout: 4
            ).exists
        )
        XCTAssertTrue(app.buttons["entry-writing-tools-bold"].exists || app.buttons["Bold"].exists)
        XCTAssertTrue(app.buttons["entry-writing-tools-italic"].exists || app.buttons["Italic"].exists)
        XCTAssertTrue(
            app.buttons["entry-writing-tools-bulletList"].exists
                || app.buttons["Bulleted List"].exists
        )
        XCTAssertTrue(
            app.buttons["entry-writing-tools-checklist"].exists
                || app.buttons["Checklist"].exists
        )
    }

    @MainActor
    func testMobileEntryToolsInsertDailyPromptAndRecapIntoBody() throws {
        let app = launchApp()

        createTodayFromMobileAdd(in: app)
        openEntryTools(in: app)

        let insertPrompt = app.buttons["entry-tools-insert-daily-prompt"]
        XCTAssertTrue(insertPrompt.waitForExistence(timeout: 6))
        insertPrompt.tap()
        XCTAssertTrue(entryBodyContains("Daily Prompt", in: app, timeout: 8))

        openEntryTools(in: app)

        let recapButton = app.buttons["entry-tools-insert-recap"]
        XCTAssertTrue(recapButton.waitForExistence(timeout: 6))
        recapButton.tap()
        XCTAssertTrue(entryBodyContains("Best moments", in: app, timeout: 8))
    }

    @MainActor
    func testMobileEntryToolsOnThisDayOpensExactSameDayEntry() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY": "1",
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY_DUPLICATE": "1"
        ])
        let firstTitle = "Prior year menu memory"
        let secondTitle = "Prior year menu memory second"

        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts[secondTitle].waitForExistence(timeout: 12))
        createTodayFromMobileAdd(in: app)
        openEntryTools(in: app)

        let firstMemory = app.buttons[
            "entry-tools-memory-10000000-0000-4000-8000-000000000003"
        ]
        let secondMemory = app.buttons[
            "entry-tools-memory-10000000-0000-4000-8000-000000000004"
        ]
        XCTAssertTrue(firstMemory.waitForExistence(timeout: 8))
        XCTAssertTrue(secondMemory.exists)
        let sheet = identifiedElement("entry-tools-sheet", in: app)
        for _ in 0..<4 where !firstMemory.isHittable {
            sheet.swipeUp()
        }
        XCTAssertTrue(
            waitForHittableInViewport(firstMemory, app: app, timeout: 4),
            "The exact first same-day memory must be reachable from Entry Tools."
        )
        firstMemory.tap()

        waitForEditorTitle(firstTitle, in: app)
        XCTAssertTrue(
            entryBodyContains(
                "Opened from the header On This Day menu.",
                in: app,
                timeout: 8
            )
        )
    }

    @MainActor
    func testMobileEntryRowContextMenuExposesMacParityActions() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let title = "Media filter hidden text"

        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        revealContextMenu(
            on: titleLabel,
            expecting: ["Open Entry"],
            in: app
        )

        XCTAssertTrue(app.buttons["Open Entry"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["Move Date"].exists)
        XCTAssertTrue(app.buttons["Copy Markdown"].exists)
        XCTAssertTrue(app.buttons["Move to Trash"].exists || app.buttons["Move 1 Entry to Trash"].exists)

        app.buttons["Move Date"].tap()
        XCTAssertTrue(identifiedElement("entry-date-editor-popover", in: app).waitForExistence(timeout: 6))
        XCTAssertTrue(app.datePickers["entry-date-editor-picker"].exists || app.staticTexts["Move Date"].exists)
    }

    @MainActor
    func testMobileBrowseTabsSwitchBetweenListCalendarMediaAndMap() throws {
        let app = launchApp()
        let title = "Browse tabs \(Int(Date().timeIntervalSince1970))"

        createEntry(title: title, body: "Browse tabs should keep the List, Calendar, Media, and Map structure.", in: app)

        let listTab = app.buttons["mobile-browse-tab-list"]
        XCTAssertTrue(listTab.waitForExistence(timeout: 8))
        listTab.tap()
        XCTAssertTrue(identifiedElement("mobile-browse-content-list", in: app).waitForExistence(timeout: 4))

        let calendarTab = app.buttons["mobile-browse-tab-calendar"]
        XCTAssertTrue(calendarTab.waitForExistence(timeout: 4))
        calendarTab.tap()
        XCTAssertTrue(identifiedElement("mobile-browse-content-calendar", in: app).waitForExistence(timeout: 4))

        let mediaTab = app.buttons["mobile-browse-tab-media"]
        XCTAssertTrue(mediaTab.waitForExistence(timeout: 4))
        mediaTab.tap()
        XCTAssertTrue(identifiedElement("mobile-browse-content-media", in: app).waitForExistence(timeout: 4))

        // Journal's Map view is the Footprint tab with entries on it.
        let mapTab = app.buttons["mobile-browse-tab-map"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 4))
        mapTab.tap()
        XCTAssertTrue(app.buttons["footprint-status"].waitForExistence(timeout: 8))
        app.buttons["mobile-tab-journals"].tap()

        listTab.tap()
        XCTAssertTrue(identifiedElement("mobile-browse-content-list", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 4))
    }

    @MainActor
    func testMobileInitialEntryLoadShowsLoadingInsteadOfEmptyState() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ENTRY_LOAD_DELAY_SECONDS": "60"
        ])

        XCTAssertTrue(
            identifiedElement("mobile-browse-content-empty", in: app)
                .waitForExistence(timeout: 8)
        )
        XCTAssertFalse(app.staticTexts["Loading journal entries"].exists)
    }

    @MainActor
    func testMobileListExplainsICloudLoadingInsteadOfLookingEmpty() throws {
        // While old entries are still arriving from iCloud, the empty list
        // must say so (with progress) rather than "write your first entry",
        // which looked like the journal was lost. Writing stays available.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_SIMULATE_ICLOUD_LOADING": "1"
        ])
        // The list row's container identifier wins over the inner one, so
        // find the loading message by its text.
        let loading = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Loading your journal from iCloud"))
            .firstMatch
        XCTAssertTrue(loading.waitForExistence(timeout: 8))
        XCTAssertTrue(loading.label.contains("Loading your journal from iCloud"), loading.label)
        XCTAssertTrue(loading.label.contains("12 of 340"), loading.label)
        let firstEntryPrompt = NSPredicate(format: "label CONTAINS %@", "write your first entry")
        XCTAssertFalse(app.staticTexts.containing(firstEntryPrompt).firstMatch.exists)
        XCTAssertTrue(app.buttons["mobile-add-button"].isHittable)
    }

    @MainActor
    func testFirstInstallCanWriteImmediatelyAndRestoreBeforeICloudIsReady() throws {
        let offlineEnvironment = [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ]
        var app = launchApp(additionalEnvironment: offlineEnvironment)
        let title = "Immediate first-install draft"
        let body = "This text is durable before the iCloud container is available."

        XCTAssertFalse(app.alerts.firstMatch.exists)
        createTodayFromMobileAdd(in: app)

        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 6))
        XCTAssertTrue(
            waitForJournalSafety("localOnly", identifier: "entry-sync-status-button", in: app, timeout: 4)
        )
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 4))
        bodyField.tap()
        typeTextAndWaitForExactValue(body, in: bodyField)
        let firstHeaderValue = try XCTUnwrap(
            app.buttons["entry-date-button"].value as? String
        )

        if app.buttons["entry-keyboard-save"].waitForExistence(timeout: 4) {
            app.buttons["entry-keyboard-save"].tap()
        }
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))
        dismissEditorKeyboardIfNeeded(in: app)
        let closeButton = app.buttons["entry-close-button"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4))
        closeButton.tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 6))
        app.terminate()

        app = launchApp(additionalEnvironment: offlineEnvironment)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["mobile-icloud-retry-button"].exists)
        openEntryFromList(title: title, in: app)
        XCTAssertEqual(
            app.buttons["entry-date-button"].value as? String,
            firstHeaderValue
        )
        let restoredTitle = app.textFields["entry-title-field"]
        XCTAssertTrue(restoredTitle.waitForExistence(timeout: 6))
        XCTAssertEqual(restoredTitle.value as? String, title)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 6))
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor
    func testFirstInstallDetailMoveToTrashIsRecoverableBeforeICloudIsReady() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ])
        let title = "Offline detail trash \(UUID().uuidString.prefix(8))"

        createEntry(
            title: title,
            body: "Move to Trash must work while this entry exists only on the iPhone.",
            in: app
        )
        openEntryFromList(title: title, in: app)

        let moreButton = app.buttons["entry-more-button"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 4))
        moreButton.tap()
        let moveMenuItem = app.buttons["entry-more-move-to-trash"].exists
            ? app.buttons["entry-more-move-to-trash"]
            : app.buttons["Move to Trash"]
        XCTAssertTrue(moveMenuItem.waitForExistence(timeout: 4))
        moveMenuItem.tap()

        let confirmation = app.buttons["Move to Trash"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 4))
        confirmation.tap()
        XCTAssertTrue(app.buttons["entry-close-button"].waitForExistence(timeout: 6))
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.staticTexts[title].waitForNonExistence(timeout: 8))
        openTrash(in: app)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
    }

    @MainActor
    func testMobileListLeftSwipeMovesEntryToRecoverableTrash() throws {
        let app = launchApp()
        let title = "Swipe trash \(UUID().uuidString.prefix(8))"

        createEntry(
            title: title,
            body: "A left swipe should expose the Trash action.",
            in: app
        )
        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        titleLabel.swipeLeft()

        let trashAction = app.buttons["mobile-entry-swipe-trash"]
        if trashAction.waitForExistence(timeout: 3) {
            trashAction.tap()
        }
        XCTAssertTrue(titleLabel.waitForNonExistence(timeout: 8))
        openTrash(in: app)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
    }

    @MainActor
    func testMobileListKeepsTrashSwipeDiscoverableWhileWriterIsReadOnly() throws {
        let writableApp = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL": "1"
        ])
        XCTAssertTrue(
            writableApp.staticTexts["Scroll fixture 01"]
                .waitForExistence(timeout: 12)
        )
        writableApp.terminate()

        let readOnlyApp = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL": "1",
            "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY": "1",
        ])
        let titleLabel = readOnlyApp.staticTexts["Scroll fixture 01"]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 12))
        titleLabel.swipeLeft()

        let trashAction = readOnlyApp.buttons["mobile-entry-swipe-trash"]
        XCTAssertTrue(trashAction.waitForExistence(timeout: 4))
        XCTAssertTrue(trashAction.isEnabled)
        trashAction.tap()
        XCTAssertTrue(
            readOnlyApp.staticTexts["Scroll fixture 01"]
                .waitForExistence(timeout: 4)
        )
    }

    @MainActor
    func testSearchFiltersTheListAndClosingSearchRestoresIt() throws {
        let kept = "Harbor walk notes"
        let other = "Grocery list"
        let app = launchApp()
        createEntry(title: kept, body: "By the harbor.", in: app)
        createEntry(title: other, body: "Milk and eggs.", in: app)

        let searchButton = app.buttons["mobile-header-search"]
        XCTAssertTrue(searchButton.waitForExistence(timeout: 8))
        searchButton.tap()
        let field = app.textFields["Search entries"]
        XCTAssertTrue(field.waitForExistence(timeout: 4))
        field.tap()
        field.typeText("harbor")

        XCTAssertTrue(app.staticTexts[kept].waitForExistence(timeout: 8))
        XCTAssertTrue(
            app.staticTexts[other].waitForNonExistence(timeout: 8),
            "Search must hide entries that do not match"
        )

        searchButton.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 4))
        XCTAssertTrue(
            app.staticTexts[other].waitForExistence(timeout: 8),
            "Closing search must clear the filter, not leave it hidden"
        )
        XCTAssertTrue(app.staticTexts[kept].exists)
    }

    @MainActor
    func testMobileHeaderTitleFoldsWhileScrollingAndReturnsAtTop() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL": "1"
        ])
        XCTAssertTrue(
            app.staticTexts["Scroll fixture 01"].waitForExistence(timeout: 12)
        )
        let title = app.staticTexts["mobile-header-title"]
        XCTAssertTrue(title.exists)
        let list = app.collectionViews["mobile-browse-content-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 4))

        dragTimelineUp(list)
        XCTAssertTrue(
            waitForCount(app.staticTexts.matching(identifier: "mobile-header-title"), toEqual: 0, timeout: 4),
            "The large title should fold away once the list scrolls"
        )
        XCTAssertTrue(app.buttons["mobile-header-more-menu"].exists)

        for _ in 0..<4 { list.swipeDown(velocity: .fast) }
        XCTAssertTrue(
            app.staticTexts["mobile-header-title"].waitForExistence(timeout: 4),
            "The title returns when the list is back at the top"
        )
    }

    @MainActor
    func testMobileListVerticalDragOnEntryScrollsWithoutRevealingTrash() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TIMELINE_SCROLL": "1"
        ])
        XCTAssertTrue(
            app.staticTexts["Scroll fixture 01"].waitForExistence(timeout: 12)
        )
        let list = app.collectionViews["mobile-browse-content-list"]
        XCTAssertTrue(list.waitForExistence(timeout: 4))

        dragTimelineUp(list)

        XCTAssertTrue(
            app.staticTexts["Scroll fixture 07"].waitForExistence(timeout: 6)
        )
        XCTAssertFalse(app.buttons["mobile-entry-swipe-trash"].exists)

        // A second immediate gesture must also move the native List. Perform
        // the drag across the List viewport, not inside a 20-point Text frame;
        // the latter synthesizes only a tiny displacement and does not model a
        // user's finger swipe. The first drag folds the big title; let that
        // resize finish so the second gesture is not aimed at a moving list.
        _ = waitForCount(
            app.staticTexts.matching(identifier: "mobile-header-title"),
            toEqual: 0,
            timeout: 3
        )
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        // The folded header gives the list more height, so the distance one
        // drag covers is not fixed; keep dragging until the target row shows.
        for _ in 0..<4 where !app.staticTexts["Scroll fixture 10"].exists {
            dragTimelineUp(list)
        }
        XCTAssertTrue(
            app.staticTexts["Scroll fixture 10"].waitForExistence(timeout: 6)
        )
        XCTAssertFalse(app.buttons["mobile-entry-swipe-trash"].exists)
    }

    @MainActor
    func testTimelinePlaceholderTapDoesNotOpenSyntheticEditor() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TIMELINE_PLACEHOLDER": "1"
        ])
        let placeholder = app.staticTexts["Loading entry…"]
        XCTAssertTrue(placeholder.waitForExistence(timeout: 12))
        XCTAssertFalse(app.staticTexts["mobile-entry-created-time"].exists)

        placeholder.press(forDuration: 0.8)
        XCTAssertFalse(app.buttons["Preview"].waitForExistence(timeout: 1))

        placeholder.tap()

        XCTAssertTrue(
            app.collectionViews["mobile-browse-content-list"]
                .waitForExistence(timeout: 3)
        )
        XCTAssertFalse(app.buttons["entry-close-button"].exists)
        XCTAssertFalse(app.otherElements["icloud-entry-download-state"].exists)
    }

    @MainActor
    func testAuthoritativeCatalogSuppressesOrphanedInventoryPlaceholder() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY": "1",
            "LOCALJOURNAL_UI_TEST_ORPHANED_TIMELINE_INVENTORY_MANUAL_RELEASE": "1"
        ])
        let inject = app.buttons[
            "ui-test-inject-orphaned-timeline-inventory"
        ]
        XCTAssertTrue(inject.waitForExistence(timeout: 8))
        inject.tap()
        let placeholder = app.staticTexts["Loading entry…"]
        XCTAssertTrue(placeholder.waitForExistence(timeout: 8))
        let release = app.buttons[
            "ui-test-release-orphaned-timeline-inventory"
        ]
        XCTAssertTrue(release.waitForExistence(timeout: 4))
        release.tap()
        XCTAssertTrue(placeholder.waitForNonExistence(timeout: 8))
        XCTAssertTrue(
            app.collectionViews["mobile-browse-content-list"]
                .waitForExistence(timeout: 3)
        )
        XCTAssertFalse(app.otherElements["icloud-entry-download-state"].exists)
    }

    @MainActor
    private func dragTimelineUp(_ list: XCUIElement) {
        let start = list.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.64)
        )
        let end = list.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.24)
        )
        start.press(
            forDuration: 0.05,
            thenDragTo: end,
            withVelocity: .fast,
            thenHoldForDuration: 0
        )
    }

    @MainActor
    func testFirstInstallAddAndKeyboardToolbarWorkBeforeICloudIsReady() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ])

        createTodayFromMobileAdd(in: app)

        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 6))
        bodyField.tap()
        typeTextAndWaitForExactValue("Local toolbar draft", in: bodyField)

        let actions: [(identifier: String, insertedText: String)] = [
            ("entry-keyboard-format-heading", "## Heading"),
            ("entry-keyboard-format-bold", "**bold text**"),
            ("entry-keyboard-format-italic", "_italic text_"),
            ("entry-keyboard-format-bullet-list", "- List item"),
            ("entry-keyboard-format-checklist", "- [ ] Task"),
        ]
        for action in actions {
            let button = app.buttons[action.identifier]
            XCTAssertTrue(button.waitForExistence(timeout: 4))
            XCTAssertTrue(button.isEnabled, "\(action.identifier) must remain enabled for a local draft")
            button.tap()
            XCTAssertTrue(entryBodyContains(action.insertedText, in: app, timeout: 4))
        }

        let save = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(save.exists)
        XCTAssertTrue(save.isEnabled)
        save.tap()

        let done = app.buttons["entry-keyboard-done"]
        XCTAssertTrue(done.exists)
        XCTAssertTrue(done.isEnabled)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 4))

        openMediaTools(in: app)
        XCTAssertTrue(
            identifiedElement("media-selection-grid", in: app)
                .waitForExistence(timeout: 6)
        )
        app.buttons["media-tools-done"].tap()
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    @MainActor
    func testFirstInstallEntryAutomaticallyAttachesThatDaysMedia() throws {
        let environment = [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1",
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT": "1"
        ]
        var app = launchApp(additionalEnvironment: environment)

        createTodayFromMobileAdd(in: app)
        XCTAssertTrue(
            identifiedElement("entry-body-media-block", in: app)
                .waitForExistence(timeout: 8)
        )
        app.buttons["entry-close-button"].tap()
        app.terminate()

        app = launchApp(additionalEnvironment: environment)
        let localEntry = app.staticTexts.matching(identifier: "mobile-entry-journal-name").firstMatch
        XCTAssertTrue(localEntry.waitForExistence(timeout: 8))
        localEntry.tap()
        XCTAssertTrue(
            identifiedElement("entry-body-media-block", in: app)
                .waitForExistence(timeout: 8)
        )
    }

    @MainActor
    func testNewEntryShowsMediaLoadingPlaceholderInsteadOfBlank() throws {
        // Issue #3: the same-day media area must not stay blank while Photos
        // is being scanned for a new entry.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT": "1",
            "LOCALJOURNAL_UI_TEST_DAY_MEDIA_DELAY_MS": "5000"
        ])

        createTodayFromMobileAdd(in: app)
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        let loading = identifiedElement("entry-body-media-loading", in: app)
        let mediaBlock = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(
            loading.waitForExistence(timeout: 1),
            "The media area stayed blank while Photos was being checked."
        )
        XCTAssertFalse(mediaBlock.exists)
        XCTAssertTrue(mediaBlock.waitForExistence(timeout: 12))
        XCTAssertTrue(loading.waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testNewEntryMediaFailureShowsRetryThatRecovers() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT": "1",
            "LOCALJOURNAL_UI_TEST_DAY_MEDIA_FAILURE": "once"
        ])

        createTodayFromMobileAdd(in: app)
        let failure = identifiedElement("entry-body-media-failed", in: app)
        XCTAssertTrue(failure.waitForExistence(timeout: 8))
        let retry = app.buttons["entry-body-media-retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 2))
        retry.tap()
        XCTAssertTrue(
            identifiedElement("entry-body-media-block", in: app)
                .waitForExistence(timeout: 8)
        )
        XCTAssertFalse(failure.exists)
    }

    @MainActor
    func testPhotoLibraryChangeAddsLateMediaToOfflineDraft() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1",
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_MEDIA": "1",
            "LOCALJOURNAL_UI_TEST_PHOTO_CHANGE_MEDIA": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT": "1"
        ])

        createTodayFromMobileAdd(in: app)
        let mediaBlock = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(mediaBlock.waitForExistence(timeout: 4))
        let twoMedia = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "2 media"),
            object: mediaBlock
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [twoMedia], timeout: 8),
            .completed,
            "The selected draft should publish its refreshed media count immediately"
        )

        // A newly created entry intentionally focuses Title, so the keyboard
        // clips the media grid below the viewport. Dismiss it and bring the
        // updated grid on screen before asserting the individual late ref.
        let keyboardDone = app.buttons["entry-keyboard-done"]
        if keyboardDone.waitForExistence(timeout: 2) {
            keyboardDone.tap()
        }
        app.scrollViews.firstMatch.swipeUp()

        let lateMedia = identifiedElement(
            "entry-body-media-cell-ui-test:first-install-day-media-late",
            in: app
        )
        XCTAssertTrue(
            lateMedia.waitForExistence(timeout: 8),
            "A PhotoKit change should refresh the selected local draft without waiting for iCloud"
        )
    }

    @MainActor
    func testMobileBottomNavShowsFiveTabs() throws {
        let app = launchApp()

        for tab in ["today", "journals", "trips", "footprint", "me"] {
            XCTAssertTrue(app.buttons["mobile-tab-\(tab)"].waitForExistence(timeout: 8), tab)
        }
        // Issue #7: Prompts is offered inside today's entry, not as a tab.
        XCTAssertFalse(app.buttons["mobile-tab-prompts"].exists)

        app.buttons["mobile-tab-today"].tap()
        XCTAssertTrue(app.buttons["today-write"].waitForExistence(timeout: 8))
        attachScreenshot(named: "shell-today", in: app)
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.staticTexts["trips-empty"].waitForExistence(timeout: 8))
        attachScreenshot(named: "shell-trips", in: app)
        app.buttons["mobile-tab-me"].tap()
        XCTAssertTrue(app.buttons["me-journals"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["settings-done"].exists)
        attachScreenshot(named: "shell-me", in: app)
        let copyright = app.staticTexts["settings-about-copyright"]
        for _ in 0..<8 where !copyright.isHittable { app.swipeUp() }
        XCTAssertTrue(copyright.isHittable)
        XCTAssertEqual(copyright.label, "© 2026 Daypost")
        let version = app.staticTexts["me-about-version"].label
        XCTAssertNotNil(
            version.range(of: #"^Version \d+(\.\d+)* \(\d+\)$"#, options: .regularExpression), version
        )
        for link in ["discord", "source", "website"] {
            XCTAssertTrue(app.descendants(matching: .any)["settings-about-\(link)"].firstMatch.exists, link)
        }
        attachScreenshot(named: "shell-me-about", in: app)
        app.buttons["mobile-tab-journals"].tap()
        XCTAssertTrue(app.buttons["mobile-header-more-menu"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["mobile-add-button"].exists)
        attachScreenshot(named: "shell-journal", in: app)
    }

    @MainActor
    func testTripsCreateATripAndAddASearchedPlace() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1"])
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.staticTexts["trips-empty"].waitForExistence(timeout: 8))
        attachScreenshot(named: "trips-empty", in: app)
        app.buttons["trips-new"].tap()
        let city = app.textFields["trip-form-city"]
        XCTAssertTrue(city.waitForExistence(timeout: 8))
        city.tap()
        city.typeText("Kyoto")
        attachScreenshot(named: "trips-create-where", in: app)
        app.buttons["trip-create-next"].tap()
        XCTAssertTrue(app.textFields["trip-form-title"].waitForExistence(timeout: 8))
        app.buttons["trip-create-next"].tap()
        attachScreenshot(named: "trips-create-wishes", in: app)
        app.buttons["trip-create-manual"].tap()
        let add = app.buttons["trip-add-place-1"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let field = app.textFields["trip-search-field"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Kinkaku-ji")
        app.buttons["trip-search-run"].tap()
        let result = app.buttons["trip-search-result"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        result.tap()
        XCTAssertTrue(app.buttons["trip-stop"].firstMatch.waitForExistence(timeout: 8))
        attachScreenshot(named: "trips-detail", in: app)
        app.buttons["trip-back"].tap()
        XCTAssertTrue(app.buttons["trip-card"].waitForExistence(timeout: 8))
        attachScreenshot(named: "trips-list", in: app)
    }

    @MainActor
    func testTripsUnderWayShowOnTodayAndAgainstTheFootprint() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1",
            "LOCALJOURNAL_UI_TEST_TRIP_ACTIVE": "1",
        ])
        app.buttons["mobile-tab-today"].tap()
        let card = app.buttons["today-trip"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        XCTAssertTrue(card.label.contains("Next: Second Temple"), card.label)
        attachScreenshot(named: "trips-today", in: app)
        card.tap()
        let summary = app.staticTexts["trip-actual-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        let counted = expectation(
            for: NSPredicate(format: "label == %@", "1 of 2 planned visited · 1 extra stop"), evaluatedWith: summary
        )
        wait(for: [counted], timeout: 10)
        attachScreenshot(named: "trips-both", in: app)
        app.buttons["trip-layer-actual"].tap()
        XCTAssertEqual(app.buttons.matching(identifier: "trip-stop").count, 1)
        attachScreenshot(named: "trips-actual", in: app)
        app.buttons["trip-add-unplanned"].tap()
        let added = expectation(
            for: NSPredicate(format: "label == %@", "2 of 3 planned visited"), evaluatedWith: summary
        )
        wait(for: [added], timeout: 10)
        app.buttons["trip-layer-plan"].tap()
        // A taller sheet draws all three rows.
        app.buttons["trip-handle"].tap()
        XCTAssertTrue(app.buttons.matching(identifier: "trip-stop").element(boundBy: 2).waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "trip-stop").count, 3)
        attachScreenshot(named: "trips-plan", in: app)
    }

    @MainActor
    func testTripsPlanScreenMovesSelectedIdeasOntoADayAndUndoes() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1"])
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.buttons["trips-new"].waitForExistence(timeout: 8))
        app.buttons["trips-new"].tap()
        let city = app.textFields["trip-form-city"]
        XCTAssertTrue(city.waitForExistence(timeout: 8))
        city.tap()
        city.typeText("Kyoto")
        app.buttons["trip-create-next"].tap()
        XCTAssertTrue(app.textFields["trip-form-title"].waitForExistence(timeout: 8))
        app.buttons["trip-create-next"].tap()
        app.buttons["trip-create-manual"].tap()
        XCTAssertTrue(app.buttons["trip-day-pool"].waitForExistence(timeout: 10))
        app.buttons["trip-day-pool"].tap()
        for name in ["Kinkaku-ji", "Gion Corner"] {
            let add = app.buttons["trip-add-pool"]
            XCTAssertTrue(add.waitForExistence(timeout: 8))
            add.tap()
            let field = app.textFields["trip-search-field"]
            XCTAssertTrue(field.waitForExistence(timeout: 8))
            field.tap()
            field.typeText(name)
            app.buttons["trip-search-run"].tap()
            let result = app.buttons["trip-search-result"].firstMatch
            XCTAssertTrue(result.waitForExistence(timeout: 8))
            result.tap()
            XCTAssertTrue(field.waitForNonExistence(timeout: 8))
        }
        let ideas = app.buttons.matching(identifier: "trip-pool-stop")
        XCTAssertTrue(ideas.element(boundBy: 1).waitForExistence(timeout: 8))
        attachScreenshot(named: "plan-ideas", in: app)
        app.buttons["trip-edit"].tap()
        XCTAssertTrue(app.staticTexts["trip-selection-title"].waitForExistence(timeout: 8))
        ideas.element(boundBy: 0).tap()
        ideas.element(boundBy: 1).tap()
        XCTAssertEqual(app.staticTexts["trip-selection-title"].label, "2 selected")
        attachScreenshot(named: "plan-select", in: app)
        app.buttons["trip-select-move"].tap()
        XCTAssertTrue(app.buttons["trip-target-1"].waitForExistence(timeout: 8))
        attachScreenshot(named: "plan-move-to", in: app)
        app.buttons["trip-target-1"].tap()
        XCTAssertTrue(app.buttons["trip-undo"].waitForExistence(timeout: 8))
        app.buttons["trip-select-done"].tap()
        app.buttons["trip-day-1"].tap()
        let stops = app.buttons.matching(identifier: "trip-stop")
        XCTAssertTrue(stops.element(boundBy: 1).waitForExistence(timeout: 8))
        let leg = app.buttons["trip-leg"].firstMatch
        XCTAssertTrue(leg.waitForExistence(timeout: 8))
        attachScreenshot(named: "plan-day", in: app)
        leg.tap()
        XCTAssertTrue(app.buttons["trip-mode-transit"].waitForExistence(timeout: 8))
        app.buttons["trip-mode-bike"].tap()
        attachScreenshot(named: "plan-leg", in: app)
        app.buttons["trip-leg-done"].tap()
        XCTAssertTrue(app.buttons["trip-edit"].waitForExistence(timeout: 8))
        app.buttons["trip-edit"].tap()
        stops.element(boundBy: 0).tap()
        app.buttons["trip-select-delete"].tap()
        let undo = app.buttons["trip-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 8))
        XCTAssertEqual(stops.count, 1)
        undo.tap()
        XCTAssertTrue(stops.element(boundBy: 1).waitForExistence(timeout: 8))
        app.buttons["trip-optimise-1"].tap()
        XCTAssertTrue(app.navigationBars["Optimise day 1"].waitForExistence(timeout: 8))
        attachScreenshot(named: "plan-optimise", in: app)
        app.navigationBars["Optimise day 1"].buttons["Done"].tap()
        XCTAssertTrue(app.navigationBars["Optimise day 1"].waitForNonExistence(timeout: 8))
        app.buttons["trip-select-done"].tap()
        app.buttons["trip-tab-summary"].tap()
        XCTAssertTrue(app.buttons["trip-overview-day"].firstMatch.waitForExistence(timeout: 8))
        attachScreenshot(named: "plan-summary", in: app)
    }

    @MainActor
    func testTripsSayWhenTheDeviceIsOffline() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_OFFLINE": "1"])
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.staticTexts["trips-offline"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["trips-empty"].exists)
        attachScreenshot(named: "trips-offline", in: app)
    }

    @MainActor
    func testTripsImportATextGuideWithAStubbedReply() throws {
        let reply = """
        {"title":"Kyoto weekend","city":"Kyoto","days":[\
        {"title":"East","places":[{"name":"Kiyomizu-dera","time":"09:00","duration_minutes":90,"confidence":1},\
        {"name":"Yasaka Shrine","confidence":1}]},\
        {"title":"West","places":[{"name":"Nowhere Soba","confidence":0.4}]}]}
        """
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1",
            "LOCALJOURNAL_UI_TEST_TRIP_AI_REPLY": reply,
            "LOCALJOURNAL_UI_TEST_TRIP_CONSENT": "1",
        ])
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.buttons["trips-import"].waitForExistence(timeout: 8))
        app.buttons["trips-import"].tap()
        let field = identifiedElement("trip-chat-field", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        attachScreenshot(named: "chat-welcome", in: app)
        field.tap()
        field.typeText("Day 1 Kiyomizu-dera then Yasaka. Day 2 a soba shop.")
        app.buttons["trip-chat-send"].tap()
        XCTAssertTrue(app.staticTexts["trip-import-consent-title"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["trip-import-request"].exists)
        attachScreenshot(named: "chat-consent", in: app)
        app.buttons["trip-import-consent"].tap()
        let card = app.buttons["trip-chat-card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        attachScreenshot(named: "chat-answer", in: app)
        card.tap()
        XCTAssertTrue(app.staticTexts["trip-import-found"].waitForExistence(timeout: 8))
        let ticks = app.buttons.matching(identifier: "trip-import-tick")
        XCTAssertEqual(ticks.count, 3)
        XCTAssertEqual(ticks.element(boundBy: 2).value as? String, "Not ticked")
        ticks.element(boundBy: 1).tap()
        XCTAssertEqual(ticks.element(boundBy: 1).value as? String, "Not ticked")
        attachScreenshot(named: "chat-review", in: app)
        app.buttons["trip-import-new-plan"].tap()
        let stop = app.buttons.matching(identifier: "trip-stop")
        XCTAssertTrue(stop.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(stop.count, 1)
        attachScreenshot(named: "chat-new-plan", in: app)
    }

    @MainActor
    func testTripsPlanWithAIThenAskAndSavePlaces() throws {
        let reply = """
        {"title":"Plan","city":"Kyoto","reply":"Both are close together.","days":[{"title":"East","places":[\
        {"name":"Kiyomizu-dera","confidence":1},{"name":"Yasaka Shrine","confidence":1}]}]}
        """
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1",
            "LOCALJOURNAL_UI_TEST_TRIP_AI_REPLY": reply,
        ])
        func plan() {
            app.buttons["trips-new"].tap()
            let city = app.textFields["trip-form-city"]
            XCTAssertTrue(city.waitForExistence(timeout: 8))
            city.tap()
            city.typeText("Kyoto")
            app.buttons["trip-create-next"].tap()
            XCTAssertTrue(app.textFields["trip-form-title"].waitForExistence(timeout: 8))
            app.buttons["trip-create-next"].tap()
            app.buttons["trip-create-ai"].tap()
            let card = app.buttons["trip-chat-card"]
            XCTAssertTrue(card.waitForExistence(timeout: 10))
            card.tap()
            XCTAssertTrue(app.staticTexts["trip-import-found"].waitForExistence(timeout: 8))
        }
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.buttons["trips-new"].waitForExistence(timeout: 8))
        plan()
        let count = app.staticTexts["trip-import-count"]
        XCTAssertEqual(count.label, "2 of 2 selected")
        app.buttons["trip-import-select-all"].tap()
        XCTAssertEqual(count.label, "0 of 2 selected")
        app.buttons["trip-import-select-all"].tap()
        app.buttons["trip-import-new-plan"].tap()
        XCTAssertTrue(app.buttons.matching(identifier: "trip-stop").element(boundBy: 1).waitForExistence(timeout: 10))

        // Asking about the plan: places it already holds arrive unticked.
        app.buttons["trip-ask"].tap()
        let field = identifiedElement("trip-chat-field", in: app)
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        field.tap()
        field.typeText("Is day one too full?")
        app.buttons["trip-chat-send"].tap()
        XCTAssertTrue(app.staticTexts["trip-chat-reply"].waitForExistence(timeout: 10))
        attachScreenshot(named: "chat-ask", in: app)
        app.buttons["trip-chat-card"].tap()
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        XCTAssertEqual(count.label, "0 of 2 selected")
        app.buttons["trip-import-select-all"].tap()
        app.buttons["trip-import-pool"].tap()
        let pool = app.buttons["trip-day-pool"]
        XCTAssertTrue(pool.waitForExistence(timeout: 10))
        let waiting = expectation(for: NSPredicate(format: "label == %@", "Ideas · 2"), evaluatedWith: pool)
        wait(for: [waiting], timeout: 10)

        app.buttons["trip-back"].tap()
        XCTAssertTrue(app.buttons["trips-new"].waitForExistence(timeout: 8))
        plan()
        app.buttons["trip-import-save-places"].tap()
        let saved = app.buttons["trips-saved"]
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["trip-create-ai"].waitForNonExistence(timeout: 8), "the create sheet stayed open")
        let reachable = expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: saved)
        wait(for: [reachable], timeout: 8)
        saved.tap()
        XCTAssertTrue(app.buttons["trip-saved-menu"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "trip-saved-menu").count, 2)
        attachScreenshot(named: "trips-saved", in: app)
    }

    @MainActor
    func testTripsImportWithoutAnAIKeyMatchesATypedList() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_TRIP_STUBS": "1"])
        app.buttons["mobile-tab-trips"].tap()
        XCTAssertTrue(app.buttons["trips-import"].waitForExistence(timeout: 8))
        app.buttons["trips-import"].tap()
        XCTAssertTrue(app.staticTexts["trip-import-no-ai"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["trip-import-connect"].exists)
        attachScreenshot(named: "chat-no-ai", in: app)
        app.buttons["trip-import-manual"].tap()
        let list = app.textViews["trip-import-manual-field"]
        XCTAssertTrue(list.waitForExistence(timeout: 8))
        list.tap()
        list.typeText("Gion\nDay 2\nArashiyama")
        app.buttons["trip-import-match"].tap()
        let card = app.buttons["trip-chat-card"]
        XCTAssertTrue(card.waitForExistence(timeout: 10))
        card.tap()
        XCTAssertTrue(app.staticTexts["trip-import-found"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons.matching(identifier: "trip-import-tick").count, 2)
    }

    @MainActor
    func testMobileHeaderMoreOnThisDayOpensSeededMemory() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ON_THIS_DAY": "1"
        ])

        openMobileMoreMenu(in: app)
        XCTAssertFalse(app.buttons["mobile-more-journal"].exists)
        let memories = app.buttons["mobile-more-on-this-day"]
        XCTAssertTrue(memories.waitForExistence(timeout: 8))
        XCTAssertTrue(memories.isEnabled)
        memories.tap()

        let header = app.staticTexts["mobile-header-title"]
        XCTAssertTrue(header.waitForExistence(timeout: 8))
        XCTAssertTrue(waitForLabel("On This Day", in: header, timeout: 6))
        XCTAssertTrue(app.staticTexts["Prior year menu memory"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testTodayPromptInEditorCanBeAnsweredSwappedAndHidden() throws {
        // Issue #7: today's entry shows one concrete prompt that can be
        // answered, swapped for another, or hidden without blocking writing.
        let app = launchApp()

        openTodayFromMobileMoreMenu(in: app)
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 12))
        let card = identifiedElement("today-prompt-card", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 6))
        let question = app.buttons["today-prompt-question"]
        XCTAssertTrue(question.waitForExistence(timeout: 4))
        let firstQuestion = question.label
        XCTAssertTrue(firstQuestion.hasSuffix("?"), "Prompt is not a concrete question: \(firstQuestion)")

        app.buttons["today-prompt-another"].tap()
        XCTAssertTrue(waitForLabelChange(of: question, from: firstQuestion, timeout: 4))
        let answeredQuestion = question.label

        app.buttons["today-prompt-answer"].tap()
        XCTAssertTrue(entryBodyContains(answeredQuestion, in: app, timeout: 8))
        XCTAssertTrue(card.waitForNonExistence(timeout: 4))
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))

        createTodayFromMobileAdd(in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        app.buttons["today-prompt-hide"].tap()
        XCTAssertTrue(card.waitForNonExistence(timeout: 4))
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue("Writing without a prompt.", in: bodyField)
    }

    @MainActor
    func testFirstInstallPromptsUsesProtectedDraftAndRestoresAfterRelaunch() throws {
        let environment = [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ]
        var app = launchApp(additionalEnvironment: environment)
        let title = "Offline prompt draft \(UUID().uuidString.prefix(8))"
        let bodySuffix = "\nProtected prompt text survives relaunch."

        openTodayFromMobileMoreMenu(in: app)
        let answer = app.buttons["today-prompt-answer"]
        XCTAssertTrue(answer.waitForExistence(timeout: 12))
        answer.tap()

        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 12))
        XCTAssertTrue(
            waitForJournalSafety("localOnly", identifier: "entry-sync-status-button", in: app, timeout: 6),
            "Today's prompt must open the protected first-install draft while iCloud is unavailable."
        )
        XCTAssertTrue(entryBodyContains("Daily Prompt", in: app, timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(bodySuffix, in: bodyField)

        if app.buttons["entry-keyboard-save"].waitForExistence(timeout: 4) {
            app.buttons["entry-keyboard-save"].tap()
        }
        dismissEditorKeyboardIfNeeded(in: app)
        XCTAssertTrue(
            waitForAutosaveToSettle(in: app, timeout: 8),
            "The protected prompt draft did not reach a stable save state before termination."
        )
        app.terminate()

        app = launchApp(additionalEnvironment: environment)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 10))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            waitForJournalSafety("localOnly", identifier: "entry-sync-status-button", in: app, timeout: 6)
        )
        waitForEditorTitle(title, in: app)
        XCTAssertTrue(entryBodyContains("Daily Prompt", in: app, timeout: 8))
        XCTAssertTrue(
            entryBodyContains(
                "Protected prompt text survives relaunch.",
                in: app,
                timeout: 8
            )
        )
    }

    @MainActor
    func testMobileHeaderMoreTagFilterShowsTaggedEntriesOnly() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_TAG_OVERFLOW": "1"
        ])
        let taggedTitle = "Tagged aurora menu fixture"
        let untaggedTitle = "Untagged menu fixture"

        XCTAssertTrue(app.staticTexts[taggedTitle].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts[untaggedTitle].waitForExistence(timeout: 12))

        openMobileMoreMenu(in: app)
        let tagsMenu = app.buttons["mobile-more-tags"].exists
            ? app.buttons["mobile-more-tags"]
            : app.buttons["Tags"]
        XCTAssertTrue(tagsMenu.waitForExistence(timeout: 4))
        tagsMenu.tap()

        let tagButton = firstExistingButton(
            identifiers: ["mobile-more-tag-aurora", "#aurora"],
            labelContains: "#aurora",
            in: app,
            timeout: 8
        )
        XCTAssertTrue(tagButton.exists)
        tagButton.tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[taggedTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[untaggedTitle].waitForNonExistence(timeout: 4))

        openMobileMoreMenu(in: app)
        XCTAssertTrue(tagsMenu.waitForExistence(timeout: 4))
        tagsMenu.tap()

        let allTags = firstExistingButton(
            identifiers: ["mobile-more-tag-all", "All Tags"],
            labelContains: "All Tags",
            in: app,
            timeout: 4
        )
        XCTAssertTrue(allTags.exists)
        allTags.tap()

        XCTAssertTrue(app.staticTexts[taggedTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[untaggedTitle].waitForExistence(timeout: 8))

        openMobileMoreMenu(in: app)
        XCTAssertTrue(tagsMenu.waitForExistence(timeout: 4))
        tagsMenu.tap()

        let browseAllTags = firstExistingButton(
            identifiers: ["mobile-more-tags-browse-all", "Browse All Tags…"],
            labelContains: "Browse All Tags",
            in: app,
            timeout: 4
        )
        XCTAssertTrue(browseAllTags.exists)
        browseAllTags.tap()

        XCTAssertTrue(identifiedElement("mobile-all-tags-sheet", in: app).waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["mobile-all-tags-tag13"].waitForExistence(timeout: 6))
        app.buttons["mobile-all-tags-done"].tap()
        XCTAssertTrue(identifiedElement("mobile-all-tags-sheet", in: app).waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testMobileStarredFilterAndUnstarFlow() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let title = "Media filter hidden text"

        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        revealContextMenu(
            on: titleLabel,
            expecting: ["Star Entry"],
            in: app
        )

        let starButton = app.buttons["Star Entry"]
        XCTAssertTrue(starButton.waitForExistence(timeout: 4))
        starButton.tap()

        openMobileMoreMenu(in: app)

        let starredFilter = app.buttons["mobile-more-starred"]
        XCTAssertTrue(starredFilter.waitForExistence(timeout: 4))
        starredFilter.tap()

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        revealContextMenu(
            on: app.staticTexts[title],
            expecting: ["Unstar Entry"],
            in: app
        )

        let unstarButton = app.buttons["Unstar Entry"]
        XCTAssertTrue(unstarButton.waitForExistence(timeout: 4))
        unstarButton.tap()

        XCTAssertTrue(app.staticTexts[title].waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testMobileTextOnlyFilterShowsTextEntries() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let textTitle = "Media filter hidden text"
        let mediaTitle = "Media filter visible"
        XCTAssertTrue(app.staticTexts[textTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[mediaTitle].waitForExistence(timeout: 8))

        openMobileMoreMenu(in: app)

        let textOnlyFilter = app.buttons["mobile-more-text-only"]
        XCTAssertTrue(textOnlyFilter.waitForExistence(timeout: 4))
        textOnlyFilter.tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[textTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[mediaTitle].waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testMobileHeaderMoreDaysWithMediaFiltersMediaEntriesOnly() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])

        XCTAssertTrue(app.staticTexts["Media filter visible"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Media filter hidden text"].waitForExistence(timeout: 8))

        openMobileMoreMenu(in: app)

        let mediaDaysButton = app.buttons["mobile-more-media-days"].exists
            ? app.buttons["mobile-more-media-days"]
            : app.buttons["Days With Media"]
        XCTAssertTrue(mediaDaysButton.waitForExistence(timeout: 4))
        mediaDaysButton.tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Media filter visible"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Media filter hidden text"].waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testMobileHeaderMoreSettingsOpensSharedSettingsSheet() throws {
        let app = launchApp()

        openMobileMoreMenu(in: app)

        let settingsButton = app.buttons["mobile-more-settings"].exists
            ? app.buttons["mobile-more-settings"]
            : app.buttons["Settings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 4))
        settingsButton.tap()

        let productSettings = identifiedElement("settings-product", in: app)
        XCTAssertTrue(
            productSettings.waitForExistence(timeout: 8)
                || app.staticTexts["Settings"].waitForExistence(timeout: 8)
        )
        if productSettings.exists {
            let appFrame = app.frame
            let settingsFrame = productSettings.frame
            XCTAssertGreaterThanOrEqual(settingsFrame.minX, appFrame.minX - 1)
            XCTAssertLessThanOrEqual(settingsFrame.maxX, appFrame.maxX + 1)
            XCTAssertGreaterThanOrEqual(
                settingsFrame.height,
                appFrame.height * 0.85
            )
        }
        XCTAssertTrue(app.staticTexts["Sync"].exists)
        XCTAssertTrue(app.staticTexts["iCloud Sync"].exists)
        XCTAssertTrue(app.staticTexts["Privacy"].exists)
        XCTAssertTrue(
            app.staticTexts.containing(
                NSPredicate(
                    format: "label CONTAINS %@",
                    "private iCloud container"
                )
            ).firstMatch.exists
        )
        XCTAssertFalse(app.buttons["settings-choose-journal-folder"].exists)
        XCTAssertFalse(app.buttons["settings-photo-settings"].exists)
        XCTAssertFalse(app.buttons["settings-advanced"].exists)

        let doneButton = app.buttons["settings-done"].exists
            ? app.buttons["settings-done"]
            : app.buttons["Done"]
        XCTAssertTrue(doneButton.waitForExistence(timeout: 4))
        doneButton.tap()

        XCTAssertTrue(app.buttons["mobile-header-more-menu"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func openFootprintFromMore(in app: XCUIApplication) {
        openMobileMoreMenu(in: app)
        let history = app.buttons["mobile-more-location-history"].exists
            ? app.buttons["mobile-more-location-history"]
            : app.buttons["Location History"]
        XCTAssertTrue(history.waitForExistence(timeout: 4))
        history.tap()
    }

    @MainActor
    func testFootprintEditingAndOverview() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_SPIKE": "1",
        ])
        openFootprintFromMore(in: app)
        let openDay = app.buttons["footprint-open-day"]
        XCTAssertTrue(openDay.waitForExistence(timeout: 30))
        openDay.tap()
        let removeJumps = app.buttons["footprint-remove-jumps"]
        XCTAssertTrue(removeJumps.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-jump", in: app)
        removeJumps.tap()
        let undo = app.buttons["footprint-undo"]
        XCTAssertTrue(undo.waitForExistence(timeout: 8))
        XCTAssertTrue(removeJumps.waitForNonExistence(timeout: 4))
        XCTAssertTrue(undo.waitForNonExistence(timeout: 14))

        let trip = app.buttons["footprint-trip"].firstMatch
        XCTAssertTrue(trip.waitForExistence(timeout: 8))
        trip.tap()
        let deleteTrip = app.buttons["Delete This Trip…"]
        XCTAssertTrue(deleteTrip.waitForExistence(timeout: 4))
        deleteTrip.tap()
        XCTAssertTrue(app.buttons["Delete Trip"].waitForExistence(timeout: 4))
        app.buttons["Delete Trip"].tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 8))
        XCTAssertTrue(trip.waitForNonExistence(timeout: 4))
        undo.tap()
        XCTAssertTrue(trip.waitForExistence(timeout: 8))

        app.buttons["footprint-day-actions"].tap()
        app.buttons["Remove a Time Range…"].tap()
        let removeRange = app.buttons["footprint-range-remove"]
        XCTAssertTrue(removeRange.waitForExistence(timeout: 8))
        removeRange.tap()
        XCTAssertTrue(app.buttons["Remove"].firstMatch.waitForExistence(timeout: 4))
        app.buttons["Remove"].firstMatch.tap()
        XCTAssertTrue(undo.waitForExistence(timeout: 8))
        app.buttons["footprint-day-actions"].tap()
        app.buttons["Restore Removed Parts"].tap()
        XCTAssertTrue(trip.waitForExistence(timeout: 8))
        app.buttons["day-back"].tap()

        let overview = app.buttons["footprint-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 8))
        overview.tap()
        XCTAssertTrue(app.buttons["footprint-overview-done"].waitForExistence(timeout: 8))
        // All time and the year both list it.
        let city = app.buttons["footprint-region-Kyoto"].firstMatch
        XCTAssertTrue(city.waitForExistence(timeout: 30))
        XCTAssertTrue(app.descendants(matching: .any)["footprint-overview-position"].firstMatch.label.hasPrefix("1 of "))
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-overview", in: app)
        city.tap()
        let day = app.buttons["footprint-region-day"].firstMatch
        XCTAssertTrue(day.waitForExistence(timeout: 8))
        day.tap()
        XCTAssertTrue(app.buttons["footprint-status"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["footprint-overview-done"].exists)
    }

    @MainActor
    func testFootprintOverviewPagesALongHistory() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_HISTORY": "2600",
        ])
        openFootprintFromMore(in: app)
        // Today's walk arrives only once the history has been written.
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 300))
        let overview = app.buttons["footprint-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 8))
        overview.tap()
        let position = app.descendants(matching: .any)["footprint-overview-position"].firstMatch
        XCTAssertTrue(position.waitForExistence(timeout: 30))
        let days = app.descendants(matching: .any)["footprint-overview-days"].firstMatch
        XCTAssertTrue(days.waitForExistence(timeout: 30))
        Thread.sleep(forTimeInterval: 4)
        XCTAssertEqual(days.label.filter(\.isNumber), "2601", days.label)
        attachScreenshot(named: "overview-all-time", in: app)
        let first = app.descendants(matching: .any)["overview-card-all"].firstMatch
        first.swipeLeft()
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(position.label.hasPrefix("2 of "), position.label)
        attachScreenshot(named: "overview-this-year", in: app)
        app.swipeLeft()
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(position.label.hasPrefix("3 of "), position.label)
        // A whole year: its own days, and its own places counted.
        let year = Calendar.current.component(.year, from: Date()) - 1
        let card = app.descendants(matching: .any)["overview-card-\(year)"].firstMatch
        XCTAssertTrue(card.exists)
        let counted = card.descendants(matching: .any)["footprint-overview-days"].firstMatch
        XCTAssertTrue(["365 days", "366 days"].contains(counted.label), counted.label)
        XCTAssertNotEqual(card.buttons["footprint-overview-cities"].label, "0 cities")
        attachScreenshot(named: "overview-last-year", in: app)
        // A sideways swipe over the map turns the cards as well; it never pans it.
        XCTAssertTrue(app.descendants(matching: .any)["overview-pager"].firstMatch.exists)
        let upper = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.22))
        upper.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.22)))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(position.label.hasPrefix("4 of "), position.label)
        attachScreenshot(named: "overview-map-swiped", in: app)
        // Opened again, it is there at once.
        app.buttons["footprint-overview-done"].tap()
        XCTAssertTrue(overview.waitForExistence(timeout: 8))
        overview.tap()
        XCTAssertTrue(position.waitForExistence(timeout: 3))
    }

    /// Frame pacing over a long history while the app pages by itself, with
    /// no queries from here in the way.
    @MainActor
    func testFootprintOverviewPacing() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_HISTORY": "2600",
            "LOCALJOURNAL_UI_TEST_AUTOPAGE": "1",
        ])
        openFootprintFromMore(in: app)
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 300))
        app.buttons["footprint-overview"].tap()
        Thread.sleep(forTimeInterval: 45)
        let pacing = app.staticTexts["footprint-overview-pacing"]
        XCTAssertTrue(pacing.label.hasPrefix("paged:"), pacing.label)
        print("OVERVIEW-PACING \(pacing.label)")
    }

    /// Frame pacing as the replay map itself counted it.
    @MainActor
    private func printReplayPacing(in app: XCUIApplication, day: String) {
        let map = app.descendants(matching: .any)["footprint-replay-map"].firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        print("REPLAY-PACING \(day): \(map.value as? String ?? "no value")")
    }

    @MainActor
    func testFootprintYearSummaryStory() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1"])
        openFootprintFromMore(in: app)
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 30))
        let overview = app.buttons["footprint-overview"]
        XCTAssertTrue(overview.waitForExistence(timeout: 8))
        overview.tap()
        let summary = app.buttons["footprint-year-summary"]
        XCTAssertTrue(summary.waitForExistence(timeout: 20))
        summary.tap()
        let position = app.staticTexts["footprint-year-position"]
        XCTAssertTrue(position.waitForExistence(timeout: 20))
        XCTAssertEqual(position.label, "1 of 12")
        XCTAssertTrue(app.buttons["footprint-year-picker"].exists)
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot(named: "year-cover", in: app)
        app.swipeLeft()
        XCTAssertTrue(app.staticTexts["2 of 12"].waitForExistence(timeout: 8) || position.label == "2 of 12")
        let next = app.buttons["footprint-year-next"]
        let shots = [2: "distance", 4: "places", 9: "month", 11: "map", 12: "share"]
        for card in 2...12 {
            if card > 2 { next.tap() }
            Thread.sleep(forTimeInterval: card == 11 ? 12 : 1)
            XCTAssertEqual(position.label, "\(card) of 12")
            if let name = shots[card] { attachScreenshot(named: "year-\(name)", in: app) }
        }
        XCTAssertFalse(next.isEnabled)
        app.buttons["footprint-year-share"].tap()
        assertPosterRendered(in: app, named: "poster-year")
        app.buttons["footprint-poster-close"].tap()
        app.buttons["footprint-year-close"].tap()
        XCTAssertTrue(summary.waitForExistence(timeout: 8))
    }

    @MainActor
    func testFootprintSharePoster() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_POSTER_PHOTOS": "1",
        ])
        openFootprintFromMore(in: app)
        let openDay = app.buttons["footprint-open-day"]
        XCTAssertTrue(openDay.waitForExistence(timeout: 30))
        openDay.tap()
        let actions = app.buttons["footprint-day-actions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 20))
        actions.tap()
        app.buttons["Share Poster…"].tap()
        // Both stays are where the day began or slept, so trimming is on show.
        assertPosterRendered(in: app, named: "poster-route-trimmed")
        let privacy = app.switches["footprint-poster-privacy"]
        privacy.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        assertPosterRendered(in: app, named: "poster-route")
        app.segmentedControls.buttons["Photos"].tap()
        assertPosterRendered(in: app, named: "poster-photos")
        let names = app.switches["footprint-poster-names"]
        names.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        app.segmentedControls.buttons["Year"].tap()
        assertPosterRendered(in: app, named: "poster-year-unnamed")
        privacy.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        names.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        app.buttons["footprint-poster-close"].tap()
        app.buttons["day-back"].tap()
        app.buttons["footprint-overview"].tap()
        let share = app.buttons["footprint-overview-share"]
        XCTAssertTrue(share.waitForExistence(timeout: 8))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: share)
        wait(for: [enabled], timeout: 20)
        share.tap()
        assertPosterRendered(in: app, named: "poster-overview")
    }

    @MainActor
    private func assertPosterRendered(in app: XCUIApplication, named name: String) {
        // The share button is live only once the picture matches the choices.
        let share = app.buttons["footprint-poster-share"]
        XCTAssertTrue(share.waitForExistence(timeout: 30), name)
        let preview = app.descendants(matching: .any)["footprint-poster-preview"].firstMatch
        XCTAssertEqual(preview.label, "Poster preview, 1080 by 1920")
        attachScreenshot(named: name, in: app)
    }

    @MainActor
    func testPhotoDayReplayShowsAnEstimatedRoute() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_FOOTPRINT_PHOTOS": "1"])
        openFootprintFromMore(in: app)
        let openDay = app.buttons["footprint-open-day"]
        XCTAssertTrue(openDay.waitForExistence(timeout: 30))
        openDay.tap()
        XCTAssertTrue(app.descendants(matching: .any)["footprint-estimated"].firstMatch.waitForExistence(timeout: 20))
        let map = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "1 estimated route")).firstMatch
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        app.buttons["replay-play"].tap()
        Thread.sleep(forTimeInterval: 8)
        attachScreenshot(named: "footprint-estimated-replay", in: app)
        printReplayPacing(in: app, day: "photo")
        Thread.sleep(forTimeInterval: 8)
        attachScreenshot(named: "footprint-estimated-day", in: app)
    }

    @MainActor
    func testTodayWriteOnAFootprintDayKeepsTheHeaderInPlace() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_INITIAL_TAB": "today", "LOCALJOURNAL_UI_TEST_FOOTPRINT_PHOTOS": "1",
        ])
        // Visiting Footprint first gives today two places.
        app.buttons["mobile-tab-footprint"].tap()
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 30))
        app.buttons["mobile-tab-today"].tap()
        let write = app.buttons["today-write"]
        XCTAssertTrue(write.waitForExistence(timeout: 12))
        write.tap()
        let done = app.buttons["entry-close-button"]
        XCTAssertTrue(done.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 8)
        attachScreenshot(named: "today-editor", in: app)
        print("CLOSE-FRAME \(done.frame)")
        XCTAssertGreaterThan(done.frame.minY, 45, "the header stays below the status bar")
    }

    /// How many fixes were recorded means nothing to the person who walked.
    @MainActor
    private func assertNoPointCounts(in app: XCUIApplication) {
        let counts = NSPredicate(format: "label CONTAINS[c] 'track point' OR label ENDSWITH[c] ' pts'")
        XCTAssertEqual(app.descendants(matching: .any).matching(counts).count, 0)
    }

    @MainActor
    func testFootprintMapModeRailCarouselAndStyle() throws {
        let app = launchApp(additionalEnvironment: ["LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1"])
        openFootprintFromMore(in: app)
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 30))
        // The panel's ▶ opens the day already playing, with its scrubber.
        app.buttons["footprint-replay"].tap()
        let play = app.buttons["replay-play"]
        XCTAssertTrue(play.waitForExistence(timeout: 12))
        XCTAssertTrue(
            XCTWaiter.wait(for: [XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "label == %@", "Pause replay"), object: play
            )], timeout: 6) == .completed, play.label
        )
        attachScreenshot(named: "footprint-panel-replay", in: app)
        app.buttons["day-back"].tap()
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 12))
        app.buttons["footprint-map-mode"].tap()
        for id in ["footprint-rail-loc", "footprint-rail-style", "footprint-rail-search", "footprint-rail-info",
                   "footprint-carousel-custom", "footprint-carousel-today", "footprint-carousel-yesterday"] {
            XCTAssertTrue(app.buttons[id].waitForExistence(timeout: 8), id)
        }
        XCTAssertTrue(app.descendants(matching: .any)["footprint-map-stats"].firstMatch.exists)
        Thread.sleep(forTimeInterval: 3)
        assertNoPointCounts(in: app)
        attachScreenshot(named: "footprint-map-mode", in: app)
        app.buttons["footprint-rail-style"].tap()
        let red = app.buttons["footprint-style-color-1"]
        XCTAssertTrue(red.waitForExistence(timeout: 8))
        red.tap()
        XCTAssertTrue(red.isSelected)
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "footprint-style", in: app)
        app.buttons["footprint-style-color-0"].tap()
        app.buttons["footprint-style-done"].tap()
        let yesterday = app.buttons["footprint-carousel-yesterday"]
        XCTAssertTrue(yesterday.waitForExistence(timeout: 8))
        yesterday.tap()
        expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: yesterday)
        waitForExpectations(timeout: 8)
        app.buttons["footprint-carousel-today"].tap()
        app.buttons["footprint-rail-info"].tap()
        XCTAssertTrue(app.buttons["footprint-info-done"].waitForExistence(timeout: 8))
        app.buttons["footprint-info-done"].tap()
        app.buttons["footprint-map-exit"].tap()
        XCTAssertTrue(app.buttons["footprint-open-day"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testOnboardingPagesSwipeBothWays() throws {
        // The seed also clears an earlier run's "welcome pages done" mark.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_ONBOARDING": "1",
        ])
        XCTAssertTrue(app.buttons["onboarding-next"].waitForExistence(timeout: 20))
        func expectPage(_ number: Int, file: StaticString = #filePath, line: UInt = #line) {
            let dots = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Page \(number) of 4")).firstMatch
            XCTAssertTrue(dots.waitForExistence(timeout: 8), "expected page \(number)", file: file, line: line)
        }
        expectPage(1)
        for page in 2...4 {
            app.swipeLeft()
            expectPage(page)
        }
        XCTAssertTrue(app.buttons["ai-checklist-step-1"].isHittable)
        for page in [3, 2, 1] {
            app.swipeRight()
            expectPage(page)
        }
        XCTAssertEqual(app.buttons["onboarding-next"].label, "Get started")
    }

    @MainActor
    func testFootprintImportShowsTimelineThenDeletesTheDay() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOOTPRINT_TRACK": "1",
            "LOCALJOURNAL_UI_TEST_ONBOARDING": "1",
        ])

        // The welcome pages swipe, and their button stays put.
        let next = app.buttons["onboarding-next"]
        XCTAssertTrue(next.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "onboarding-1", in: app)
        let place = next.frame
        app.swipeLeft()
        Thread.sleep(forTimeInterval: 1.5)
        attachScreenshot(named: "onboarding-2", in: app)
        XCTAssertEqual(next.frame, place)
        app.swipeLeft()
        Thread.sleep(forTimeInterval: 1.5)
        // Photos are unavailable here; refusing them must only explain.
        XCTAssertEqual(next.label, "Allow Photos")
        attachScreenshot(named: "onboarding-3", in: app)
        next.tap()
        XCTAssertTrue(app.staticTexts["onboarding-photo-note"].waitForExistence(timeout: 8))
        attachScreenshot(named: "onboarding-3-denied", in: app)
        next.tap()
        XCTAssertTrue(app.buttons["ai-checklist-step-1"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 1)
        attachScreenshot(named: "onboarding-4", in: app)
        app.buttons["onboarding-secondary"].tap()

        // It ends on Journal.
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["mobile-tab-journals"].isSelected)
        app.buttons["mobile-tab-footprint"].tap()

        let openDay = app.buttons["footprint-open-day"]
        XCTAssertTrue(openDay.waitForExistence(timeout: 30))
        // The import notice leaves by itself; let the map settle too.
        XCTAssertTrue(app.staticTexts["footprint-message"].waitForNonExistence(timeout: 14))
        Thread.sleep(forTimeInterval: 4)
        attachScreenshot(named: "footprint-home", in: app)
        assertNoPointCounts(in: app)
        // The seeded walk shows by hour, with its stays over the map.
        XCTAssertTrue(app.descendants(matching: .any)["footprint-hourly"].firstMatch.exists)
        XCTAssertTrue(app.buttons["footprint-stay-chips"].exists)
        // The panel's Share is the poster, with its trimming on.
        app.buttons["footprint-share"].tap()
        assertPosterRendered(in: app, named: "footprint-share")
        XCTAssertEqual(app.switches["footprint-poster-privacy"].value as? String, "1")
        app.buttons["footprint-poster-close"].tap()
        // A day chip opens its own date, not a neighbour's.
        let twoDaysAgo = Calendar.current.date(byAdding: .day, value: -2, to: Date())!
        let keyFormat = DateFormatter()
        keyFormat.dateFormat = "yyyy-MM-dd"
        let key = keyFormat.string(from: twoDaysAgo)
        let chip = app.buttons["day-chip-\(key)"]
        XCTAssertTrue(chip.waitForExistence(timeout: 8), key)
        chip.tap()
        let chosen = twoDaysAgo.formatted(.dateTime.weekday(.abbreviated))
        XCTAssertTrue(chip.label.hasPrefix(chosen), chip.label)
        XCTAssertTrue(NSPredicate(format: "isSelected == true").evaluate(with: chip))
        app.buttons["day-chip-\(keyFormat.string(from: Date()))"].tap()
        let week = app.buttons["footprint-scope-week"]
        XCTAssertTrue(week.waitForExistence(timeout: 8))
        week.tap()
        XCTAssertTrue(app.buttons["footprint-open-overview"].waitForExistence(timeout: 12))
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "footprint-week", in: app)
        app.buttons["footprint-share"].tap()
        assertPosterRendered(in: app, named: "footprint-share-week")
        app.buttons["footprint-poster-close"].tap()
        app.buttons["footprint-scope-all"].tap()
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-all-time", in: app)
        app.buttons["footprint-actions"].tap()
        app.buttons["Explored Fog"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["footprint-fog"].firstMatch.waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "footprint-fog", in: app)
        app.buttons["footprint-actions"].tap()
        app.buttons["Explored Fog"].tap()
        app.buttons["footprint-actions"].tap()
        app.buttons["Heatmap"].tap()
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "footprint-heat", in: app)
        app.buttons["footprint-actions"].tap()
        app.buttons["Heatmap"].tap()
        app.buttons["footprint-scope-day"].tap()

        XCTAssertTrue(openDay.waitForExistence(timeout: 8))
        openDay.tap()
        let firstStay = app.buttons["footprint-stay-1"]
        XCTAssertTrue(firstStay.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["footprint-stay-2"].exists)
        app.buttons["replay-play"].tap()
        Thread.sleep(forTimeInterval: 9)
        attachScreenshot(named: "footprint-replaying", in: app)
        printReplayPacing(in: app, day: "recorded")
        app.sliders["footprint-scrubber"].adjust(toNormalizedSliderPosition: 0.5)
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-day", in: app)
        // Tapping a place zooms to it; tapping it again shows the whole day.
        firstStay.tap()
        XCTAssertTrue(app.buttons["footprint-callout"].waitForExistence(timeout: 8))
        XCTAssertTrue(firstStay.isSelected)
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-zoomed", in: app)
        firstStay.tap()
        XCTAssertTrue(app.buttons["footprint-callout"].waitForNonExistence(timeout: 8))
        // A pin selects the same way, and a tap on bare map lets go.
        let pin = app.buttons["Place 2"].firstMatch
        XCTAssertTrue(pin.waitForExistence(timeout: 8))
        pin.tap()
        XCTAssertTrue(app.buttons["footprint-callout"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["footprint-stay-2"].isSelected)
        Thread.sleep(forTimeInterval: 2)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.2)).tap()
        XCTAssertTrue(app.buttons["footprint-callout"].waitForNonExistence(timeout: 8))
        app.buttons["footprint-rename-1"].tap()
        XCTAssertTrue(app.buttons["footprint-rename-save"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 3)
        attachScreenshot(named: "footprint-rename", in: app)
        app.buttons["Cancel"].firstMatch.tap()

        // Writing starts on Today; the day view only shows the day.
        XCTAssertFalse(app.buttons["footprint-write-entry"].exists)
        app.buttons["day-back"].tap()
        app.buttons["mobile-tab-today"].tap()
        let todayWrite = app.buttons["today-write"]
        XCTAssertTrue(todayWrite.waitForExistence(timeout: 8))
        todayWrite.tap()
        let body = app.descendants(matching: .any)["entry-body-field"].firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 12))
        body.tap()
        app.typeText("Walked to the market.")
        let close = app.buttons["entry-close-button"]
        close.tap()
        Thread.sleep(forTimeInterval: 5)
        func waitUntil(_ predicate: String, _ element: XCUIElement) {
            expectation(for: NSPredicate(format: predicate), evaluatedWith: element)
            waitForExpectations(timeout: 20)
        }
        // Done may close the editor or only end editing; either way the
        // entry, without the keyboard, shows its day's footprint.
        if todayWrite.isHittable {
            app.buttons["mobile-tab-journals"].tap()
            let row = app.staticTexts["Walked to the market."].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 12))
            row.tap()
        }
        XCTAssertTrue(close.waitForExistence(timeout: 12))
        // The seeded walk is on today's date at any hour.
        XCTAssertTrue(app.buttons["editor-footprint-strip"].waitForExistence(timeout: 12))
        // Let the editor finish opening before closing it.
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "editor-footprint", in: app)
        close.tap()
        let footprintTab = app.buttons["mobile-tab-footprint"]
        waitUntil("isHittable == true", footprintTab)
        footprintTab.tap()
        waitUntil("isSelected == true", footprintTab)

        let actions = app.buttons["footprint-actions"]
        expectation(for: NSPredicate(format: "isHittable == true"), evaluatedWith: actions)
        waitForExpectations(timeout: 15)
        actions.tap()
        app.buttons["Footprint Settings…"].tap()
        XCTAssertTrue(app.switches["footprint-record-toggle"].waitForExistence(timeout: 8))
        attachScreenshot(named: "footprint-settings", in: app)
        let diagnostics = app.buttons["footprint-diagnostics"]
        for _ in 0..<4 where !diagnostics.isHittable { app.swipeUp() }
        diagnostics.tap()
        XCTAssertTrue(app.descendants(matching: .any)["footprint-points-today"].firstMatch.waitForExistence(timeout: 8))
        attachScreenshot(named: "footprint-diagnostics", in: app)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.buttons["footprint-settings-done"].tap()

        XCTAssertTrue(openDay.waitForExistence(timeout: 8))
        openDay.tap()
        let dayActions = app.buttons["footprint-day-actions"]
        XCTAssertTrue(dayActions.waitForExistence(timeout: 8))
        XCTAssertTrue(firstStay.waitForExistence(timeout: 12))
        dayActions.tap()
        app.buttons["Delete This Day's Footprint…"].tap()
        app.buttons["Delete footprint"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["footprint-empty-title"].waitForExistence(timeout: 8))
        XCTAssertFalse(firstStay.exists)
        XCTAssertFalse(app.buttons["Build from Photos"].exists)
        app.buttons["day-back"].tap()
        XCTAssertTrue(app.staticTexts["footprint-empty-title"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "footprint-empty", in: app)

        // Today with a footprint-free day, and the way back to it.
        app.buttons["mobile-tab-today"].tap()
        XCTAssertTrue(app.buttons["today-write"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 2)
        attachScreenshot(named: "today-after", in: app)
    }

    @MainActor
    func testMobileHeaderMoreLocationHistoryOpensFootprint() throws {
        let app = launchApp()
        openFootprintFromMore(in: app)
        XCTAssertTrue(app.buttons["footprint-status"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["mobile-tab-footprint"].isSelected)
    }

    @MainActor
    func testMobileLongPressSelectShowsBatchToolbar() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let title = "Media filter hidden text"

        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        revealContextMenu(
            on: titleLabel,
            expecting: ["Select"],
            in: app
        )

        let selectButton = app.buttons["Select"]
        XCTAssertTrue(selectButton.waitForExistence(timeout: 4))
        selectButton.tap()

        XCTAssertTrue(identifiedElement("mobile-selection-toolbar", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["mobile-selection-count"].exists || app.staticTexts["1 selected"].exists)
        XCTAssertTrue(app.buttons["mobile-selection-move-to-trash"].exists || app.buttons["Move to Trash"].exists)
    }

    @MainActor
    func testMobileBatchMoveToTrashRemovesEverySelectedEntry() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let firstTitle = "Media filter visible"
        let secondTitle = "Media filter hidden text"

        let firstLabel = app.staticTexts[firstTitle]
        let secondLabel = app.staticTexts[secondTitle]
        XCTAssertTrue(firstLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(secondLabel.waitForExistence(timeout: 8))

        revealContextMenu(
            on: firstLabel,
            expecting: ["Select"],
            in: app
        )

        let selectButton = app.buttons["Select"]
        XCTAssertTrue(selectButton.waitForExistence(timeout: 4))
        selectButton.tap()

        XCTAssertTrue(identifiedElement("mobile-selection-toolbar", in: app).waitForExistence(timeout: 4))
        secondLabel.tap()

        let selectionCount = app.staticTexts["mobile-selection-count"]
        XCTAssertTrue(selectionCount.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForLabel("2 selected", in: selectionCount, timeout: 4))

        app.buttons["mobile-selection-move-to-trash"].tap()

        XCTAssertTrue(firstLabel.waitForNonExistence(timeout: 6))
        XCTAssertTrue(secondLabel.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testMobileSelectionActionsSelectAllClearAndBatchTrash() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let firstTitle = "Media filter visible"
        let secondTitle = "Media filter hidden text"

        let firstLabel = app.staticTexts[firstTitle]
        let secondLabel = app.staticTexts[secondTitle]
        XCTAssertTrue(firstLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(secondLabel.waitForExistence(timeout: 8))

        revealContextMenu(
            on: firstLabel,
            expecting: ["Select"],
            in: app
        )

        let selectButton = app.buttons["Select"]
        XCTAssertTrue(selectButton.waitForExistence(timeout: 4))
        selectButton.tap()

        let selectionCount = app.staticTexts["mobile-selection-count"]
        XCTAssertTrue(selectionCount.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForLabel("1 selected", in: selectionCount, timeout: 4))

        app.buttons["mobile-selection-actions"].tap()
        let selectAll = app.buttons["mobile-selection-select-all"].exists
            ? app.buttons["mobile-selection-select-all"]
            : app.buttons["Select All"]
        XCTAssertTrue(selectAll.waitForExistence(timeout: 4))
        selectAll.tap()
        XCTAssertTrue(waitForLabel("2 selected", in: selectionCount, timeout: 4))

        app.buttons["mobile-selection-actions"].tap()
        let clearSelection = app.buttons["mobile-selection-clear-selection"].exists
            ? app.buttons["mobile-selection-clear-selection"]
            : app.buttons["Clear Selection"]
        XCTAssertTrue(clearSelection.waitForExistence(timeout: 4))
        clearSelection.tap()
        XCTAssertTrue(waitForLabel("0 selected", in: selectionCount, timeout: 4))

        app.buttons["mobile-selection-actions"].tap()
        XCTAssertTrue(selectAll.waitForExistence(timeout: 4))
        selectAll.tap()
        XCTAssertTrue(waitForLabel("2 selected", in: selectionCount, timeout: 4))

        app.buttons["mobile-selection-move-to-trash"].tap()

        XCTAssertTrue(firstLabel.waitForNonExistence(timeout: 6))
        XCTAssertTrue(secondLabel.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testMobileTrashRestoreAndPermanentDeleteFlow() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let title = "Trash actions \(Int(Date().timeIntervalSince1970))"

        createEntry(
            title: title,
            body: "Created by the isolated restore and permanent-delete UI test.",
            in: app
        )

        moveEntryToTrashBySwipe(title: title, in: app)
        openTrash(in: app)

        let trashLabel = app.staticTexts[title]
        XCTAssertTrue(trashLabel.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["mobile-trash-select"].exists)
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
        trashLabel.swipeRight()
        let restoreButton = app.buttons["mobile-trash-swipe-restore"].exists
            ? app.buttons["mobile-trash-swipe-restore"]
            : app.buttons["Restore"]
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 4))
        restoreButton.tap()
        let headerTitle = app.staticTexts["mobile-header-title"]
        XCTAssertTrue(headerTitle.waitForExistence(timeout: 6))
        XCTAssertTrue(waitForLabel("All Entries", in: headerTitle, timeout: 6))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))

        app.buttons["mobile-tab-journals"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))

        moveEntryToTrashBySwipe(title: title, in: app)
        openTrash(in: app)

        let deletedTrashLabel = app.staticTexts[title]
        XCTAssertTrue(deletedTrashLabel.waitForExistence(timeout: 8))
        deletedTrashLabel.swipeLeft()
        let deleteButton = app.buttons[
            "mobile-trash-swipe-delete-permanently"
        ].exists
            ? app.buttons["mobile-trash-swipe-delete-permanently"]
            : app.buttons["Delete Permanently"]
        XCTAssertTrue(deleteButton.waitForExistence(timeout: 4))
        deleteButton.tap()

        let confirmDelete = app.buttons["Delete Permanently"]
        XCTAssertTrue(confirmDelete.waitForExistence(timeout: 4))
        confirmDelete.tap()

        XCTAssertTrue(deletedTrashLabel.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testMobileTrashRowRestoreStaysExactDuringMultiSelection() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let targetTitle = "Media filter visible"
        let otherTitle = "Media filter hidden text"

        moveEntryToTrash(title: targetTitle, in: app)
        moveEntryToTrash(title: otherTitle, in: app)
        openTrash(in: app)

        selectTrashRowsForExactAction(
            targetTitle: targetTitle,
            otherTitle: otherTitle,
            in: app
        )
        let targetTrashLabel = app.staticTexts[targetTitle]
        revealContextMenu(
            on: targetTrashLabel,
            expecting: ["mobile-trash-restore-entry", "Restore Entry"],
            in: app
        )
        XCTAssertTrue(
            waitForLabel(
                "2 selected",
                in: app.staticTexts["mobile-selection-count"],
                timeout: 2
            )
        )
        let restore = app.buttons["mobile-trash-restore-entry"].exists
            ? app.buttons["mobile-trash-restore-entry"]
            : app.buttons["Restore Entry"]
        XCTAssertTrue(restore.waitForExistence(timeout: 4))
        restore.tap()

        XCTAssertTrue(app.staticTexts[targetTitle].waitForExistence(timeout: 8))
        openTrash(in: app)
        XCTAssertTrue(app.staticTexts[otherTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[targetTitle].waitForNonExistence(timeout: 4))
    }

    @MainActor
    func testMobileTrashRowPermanentDeleteStaysExactDuringMultiSelection() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])
        let targetTitle = "Media filter visible"
        let otherTitle = "Media filter hidden text"

        moveEntryToTrash(title: targetTitle, in: app)
        moveEntryToTrash(title: otherTitle, in: app)
        openTrash(in: app)

        selectTrashRowsForExactAction(
            targetTitle: targetTitle,
            otherTitle: otherTitle,
            in: app
        )
        let deleteTarget = app.staticTexts[targetTitle]
        revealContextMenu(
            on: deleteTarget,
            expecting: ["mobile-trash-delete-permanently", "Delete Permanently"],
            in: app
        )
        XCTAssertTrue(
            waitForLabel(
                "2 selected",
                in: app.staticTexts["mobile-selection-count"],
                timeout: 2
            )
        )
        let delete = app.buttons["mobile-trash-delete-permanently"].exists
            ? app.buttons["mobile-trash-delete-permanently"]
            : app.buttons["Delete Permanently"]
        XCTAssertTrue(delete.waitForExistence(timeout: 4))
        delete.tap()
        let confirm = app.buttons["Delete Permanently"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 4))
        confirm.tap()

        XCTAssertTrue(deleteTarget.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[otherTitle].waitForExistence(timeout: 8))
    }

    @MainActor
    func testMobileSameDayEntriesOpenDistinctDraftsByEntryID() throws {
        let app = launchApp()
        let stamp = Int(Date().timeIntervalSince1970)
        let firstTitle = "Same day first \(stamp)"
        let secondTitle = "Same day second \(stamp)"

        createEntry(title: firstTitle, body: "First same-day draft.", in: app)
        createEntry(title: secondTitle, body: "Second same-day draft.", in: app)

        openEntryFromList(title: secondTitle, in: app)
        assertEditorTitle(secondTitle, in: app)
        app.buttons["entry-close-button"].tap()

        openEntryFromList(title: firstTitle, in: app)
        assertEditorTitle(firstTitle, in: app)
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[secondTitle].waitForExistence(timeout: 8))
    }

    @MainActor
    func testOfflinePlusCreatesTwoDistinctSameDayDrafts() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let firstTitle = "Offline same-day first \(stamp)"
        let secondTitle = "Offline same-day second \(stamp)"

        createEntry(title: firstTitle, body: "First offline body.", in: app)
        createEntry(title: secondTitle, body: "Second offline body.", in: app)
        XCTAssertTrue(app.staticTexts[firstTitle].exists)
        XCTAssertTrue(app.staticTexts[secondTitle].exists)

        app.terminate()
        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FIRST_INSTALL_OFFLINE": "1"
        ])
        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[secondTitle].waitForExistence(timeout: 8))
    }

    @MainActor
    func testNilBaseDraftAutosavesTwiceWithoutCreatingDuplicateAfterRelaunch() throws {
        var app = launchApp()
        let stamp = UUID().uuidString.prefix(8)
        let firstTitle = "Nil base first \(stamp)"
        let latestTitle = "\(firstTitle) latest"
        let firstBody = "First nil-base autosave body \(stamp)."
        let latestBodySuffix = " Latest body persisted."

        openTodayFromMobileMoreMenu(in: app)

        var titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(firstTitle, in: titleField)
        var bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(firstBody, in: bodyField)
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))

        titleField = app.textFields["entry-title-field"]
        titleField.tap()
        appendTextAndWaitForExactValue(" latest", in: titleField)
        XCTAssertEqual(titleField.value as? String, latestTitle)
        bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(latestBodySuffix, in: bodyField)
        XCTAssertEqual(bodyField.value as? String, firstBody + latestBodySuffix)
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        XCTAssertEqual(titleField.value as? String, latestTitle)

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        let journals = app.buttons["mobile-tab-journals"]
        XCTAssertTrue(journals.waitForExistence(timeout: 8))
        journals.tap()
        XCTAssertTrue(app.staticTexts[latestTitle].waitForExistence(timeout: 8))
        XCTAssertEqual(exactStaticTextCount(firstTitle, in: app), 0)
        XCTAssertEqual(exactStaticTextCount(latestTitle, in: app), 1)

        app.terminate()
        app = launchApp()
        XCTAssertTrue(app.staticTexts[latestTitle].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(firstTitle, in: app), 0)
        XCTAssertEqual(exactStaticTextCount(latestTitle, in: app), 1)

        openEntryFromList(title: latestTitle, in: app)
        assertEditorTitle(latestTitle, in: app)
        XCTAssertTrue(entryBodyContains(firstBody + latestBodySuffix, in: app, timeout: 8))
    }

    @MainActor
    func testImmediateCloseWaitsForDurableSaveAndRelaunchHasNoConflictCopy() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Immediate close \(stamp)"
        let body = "Closing immediately must await the canonical save."

        createTodayFromMobileAdd(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(body, in: bodyField)
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 8))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testNilBaseDraftRecoverySurvivesTerminationBeforeFirstCanonicalSave() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS": "8000"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Nil recovery \(stamp)"
        let body = "This nil-base draft exists only in durable recovery."

        openTodayFromMobileMoreMenu(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(body, in: bodyField)
        let recoveryDeadline = Date().addingTimeInterval(0.7)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < recoveryDeadline
        app.terminate()

        app = launchApp()
        openTodayFromMobileMoreMenu(in: app)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 8))

        let recoveredBody = focusEditableBodyField(in: app)
        recoveredBody.tap()
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        let journals = app.buttons["mobile-tab-journals"]
        XCTAssertTrue(journals.waitForExistence(timeout: 8))
        journals.tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
    }

    @MainActor
    func testPendingCreateCrashRelaunchUsesStableEntryIDWithoutDuplicate() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_CREATE_PENDING_AFTER_COMMIT": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Pending create \(stamp)"
        let body = "A committed pending create must remain one logical entry."

        openTodayFromMobileMoreMenu(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(body, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 8))
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testCancelledPendingCreateMaterializesExactRevisionWithoutDuplicate() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_CREATE_PENDING_AFTER_COMMIT": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Cancelled pending \(stamp)"
        let body = "A cancelled confirmation remains unknown until an explicit retry."

        openTodayFromMobileMoreMenu(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        XCTAssertTrue(titleField.isEnabled)
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(body, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        let pendingSaveState = identifiedElement(
            "ui-test-editor-save-state",
            in: app
        )
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: pendingSaveState,
                timeout: 8
            )
        )

        let forceTimeout = app.buttons["ui-test-force-root-close-timeout"]
        XCTAssertTrue(forceTimeout.waitForExistence(timeout: 4))
        forceTimeout.tap()
        XCTAssertTrue(
            waitForLabelToChange(
                from: "Confirming save...",
                in: pendingSaveState,
                timeout: 6
            )
        )
        XCTAssertFalse(app.staticTexts["Reload required"].exists)
        XCTAssertFalse(app.staticTexts["Save failed"].exists)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 12))

        XCTAssertTrue(saveButton.isEnabled)
        XCTAssertTrue(saveButton.isHittable)
        saveButton.tap()
        let retrySettled = waitForAutosaveToSettle(in: app, timeout: 12)
        let retryState = identifiedElement("ui-test-editor-save-state", in: app)
        XCTAssertTrue(
            retrySettled,
            "Retry remained in save state: \(retryState.exists ? retryState.label : "none")"
        )
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        let journals = app.buttons["mobile-tab-journals"]
        XCTAssertTrue(journals.waitForExistence(timeout: 8))
        journals.tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(body, in: app, timeout: 8))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testDelayedSaveRebasesNewerDraftWithoutCreatingConflictCopy() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS": "4000"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Delayed rebase \(stamp)"
        let firstBody = "First in-flight revision."
        let newerSuffix = " Newer text typed before it completed."

        createTodayFromMobileAdd(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(firstBody, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        replaceTextAndWaitForExactValue(firstBody + newerSuffix, in: bodyField)
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 16))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 16))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(firstBody + newerSuffix, in: app, timeout: 20))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testPendingRejectedCloseKeepsUnsavedDraftMounted() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let rejectedSuffix = " The rejected edit must remain mounted."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(rejectedSuffix, in: bodyField)
        dismissEditorKeyboardIfNeeded(in: app)
        let closeButton = app.buttons["entry-close-button"]
        XCTAssertTrue(closeButton.waitForExistence(timeout: 4))
        closeButton.tap()

        let saveState = identifiedElement("ui-test-editor-save-state", in: app)
        XCTAssertTrue(saveState.waitForExistence(timeout: 8))
        XCTAssertTrue(
            waitForLabel("Save failed", in: saveState, timeout: 4),
            "The rejected pending save did not reach its visible failure terminal."
        )
        XCTAssertTrue(
            waitForHittableInViewport(
                closeButton,
                app: app,
                timeout: 4
            ),
            "A rejected save must return the hoisted editor presentation to its interactive origin."
        )
        assertEditorTitle(title, in: app)
        XCTAssertTrue(
            entryBodyContains(
                originalBody + rejectedSuffix,
                in: app,
                timeout: 4
            )
        )
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
    }

    @MainActor
    func testProjectionRecoveryTerminalExitsPendingAndKeepsDraftMounted() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_RECOVERY_REQUIRED": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let suffix = " Projection recovery must exit pending without unmounting."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(suffix, in: bodyField)
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.staticTexts["Reload required"].waitForExistence(timeout: 6))
        XCTAssertNotEqual(
            identifiedElement("ui-test-editor-save-state", in: app).label,
            "Confirming save..."
        )
        assertEditorTitle(title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + suffix, in: app, timeout: 4)
        )
        XCTAssertFalse(app.buttons["mobile-add-button"].exists)
    }

    @MainActor
    func testDurableDraftRecoveryRestoresExactBaseAfterTerminateAndRelaunch() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let recoveredSuffix = " Durable recovery survives termination."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        replaceTextAndWaitForExactValue(originalBody + recoveredSuffix, in: bodyField)
        let recoveryDeadline = Date().addingTimeInterval(0.7)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < recoveryDeadline
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + recoveredSuffix, in: app, timeout: 8)
        )
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)

        let recoveredBody = focusEditableBodyField(in: app)
        recoveredBody.tap()
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + recoveredSuffix, in: app, timeout: 8)
        )
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testBackgroundCancellationAfterRecoveryBarrierMakesNoCanonicalWrite() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_RETURN_BARRIER": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let recoveredSuffix = " Recovery completed before background cancellation."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(recoveredSuffix, in: bodyField)
        let start = app.buttons["ui-test-start-background-save"]
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        start.tap()

        let expire = app.buttons["ui-test-expire-background-save"]
        XCTAssertTrue(expire.waitForExistence(timeout: 8))
        expire.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        let callCount = app.staticTexts["ui-test-save-entry-call-count"]
        XCTAssertTrue(callCount.waitForExistence(timeout: 4))
        XCTAssertEqual(callCount.label, "0")
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + recoveredSuffix, in: app, timeout: 8)
        )
    }

    @MainActor
    func testRepeatedBackgroundTransitionPersistsNewestRecoveryBeforeExpiration() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_RETURN_BARRIER": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let firstSuffix = " First background recovery generation."
        let newestSuffix = " Newest generation must win."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        replaceTextAndWaitForExactValue(originalBody + firstSuffix, in: bodyField)

        let start = app.buttons["ui-test-start-background-save"]
        XCTAssertTrue(start.waitForExistence(timeout: 4))
        start.tap()
        let expire = app.buttons["ui-test-expire-background-save"]
        XCTAssertTrue(expire.waitForExistence(timeout: 8))

        bodyField.tap()
        appendTextAndWaitForExactValue(newestSuffix, in: bodyField)
        let queueNewest = app.buttons[
            "ui-test-queue-newer-background-recovery"
        ]
        XCTAssertTrue(queueNewest.waitForExistence(timeout: 4))
        queueNewest.tap()

        let durableGeneration = app.staticTexts[
            "ui-test-durable-draft-recovery-generation"
        ]
        XCTAssertTrue(durableGeneration.waitForExistence(timeout: 4))
        let durabilityDeadline = Date().addingTimeInterval(8)
        while durableGeneration.label != "2", Date() < durabilityDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(durableGeneration.label, "2")

        expire.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        let callCount = app.staticTexts["ui-test-save-entry-call-count"]
        XCTAssertTrue(callCount.waitForExistence(timeout: 4))
        XCTAssertEqual(callCount.label, "0")
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(
                originalBody + firstSuffix + newestSuffix,
                in: app,
                timeout: 8
            )
        )
    }

    @MainActor
    func testDraftSaveInvokesExactlyOneScopedRepositoryCallback() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_CALLBACK_COUNT": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let suffix = " Scoped callback executes exactly once."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(suffix, in: bodyField)

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))

        let canonicalCallCount = app.staticTexts[
            "ui-test-save-entry-call-count"
        ]
        let conflictCopyCallCount = app.staticTexts[
            "ui-test-save-conflict-copy-call-count"
        ]
        XCTAssertTrue(canonicalCallCount.waitForExistence(timeout: 4))
        XCTAssertTrue(conflictCopyCallCount.waitForExistence(timeout: 4))
        XCTAssertEqual(canonicalCallCount.label, "1")
        XCTAssertEqual(conflictCopyCallCount.label, "0")

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + suffix, in: app, timeout: 8)
        )
    }

    @MainActor
    func testIndeterminateDraftLeaseRequiresRestartAndNeverRetries() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_SAVE_CALLBACK_COUNT": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_LEASE_INDETERMINATE": "1"
        ])
        let title = "Media filter visible"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(
            " First commit has an indeterminate recovery release.",
            in: bodyField
        )

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            app.staticTexts["Restart Daypost"].waitForExistence(timeout: 12)
        )

        let canonicalCallCount = app.staticTexts[
            "ui-test-save-entry-call-count"
        ]
        XCTAssertTrue(canonicalCallCount.waitForExistence(timeout: 4))
        XCTAssertEqual(canonicalCallCount.label, "1")

        bodyField.tap()
        appendTextAndWaitForExactValue(
            " A newer draft must stay in memory without retrying.",
            in: bodyField
        )
        saveButton.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertEqual(canonicalCallCount.label, "1")
        XCTAssertTrue(app.staticTexts["Restart Daypost"].exists)

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 2))
        XCTAssertEqual(canonicalCallCount.label, "1")
    }

    @MainActor
    func testCrossWindowDiscardFloorBlocksCachedCanonicalAndConflictCopySave() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_RETURN_BARRIER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_DISCARD_FLOOR": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let suffix = " This discarded draft must stay mounted but never be written."
        let latestBody = originalBody + suffix

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(suffix, in: bodyField)

        // Start the deterministic background checkpoint. It writes the exact
        // record, then pauses before ContentView updates its in-memory durable-
        // generation cache. An independent store models another window
        // discarding the lineage before the original callback is released.
        let startCheckpoint = app.buttons["ui-test-start-background-save"]
        XCTAssertTrue(startCheckpoint.waitForExistence(timeout: 4))
        startCheckpoint.tap()
        let discardAndRelease = app.buttons[
            "ui-test-discard-draft-recovery-and-release"
        ]
        XCTAssertTrue(discardAndRelease.waitForExistence(timeout: 8))
        discardAndRelease.tap()
        XCTAssertTrue(
            app.staticTexts["ui-test-draft-recovery-floor-discarded"]
                .waitForExistence(timeout: 8)
        )
        let durableGeneration = app.staticTexts[
            "ui-test-durable-draft-recovery-generation"
        ]
        XCTAssertTrue(durableGeneration.waitForExistence(timeout: 4))
        let durableDeadline = Date().addingTimeInterval(8)
        while durableGeneration.label == "0", Date() < durableDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertNotEqual(durableGeneration.label, "0")

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()

        let saveState = identifiedElement("ui-test-editor-save-state", in: app)
        XCTAssertTrue(saveState.waitForExistence(timeout: 8))
        XCTAssertEqual(saveState.label, "Save failed")
        XCTAssertEqual(bodyField.value as? String, latestBody)
        let canonicalCallCount = app.staticTexts[
            "ui-test-save-entry-call-count"
        ]
        let conflictCopyCallCount = app.staticTexts[
            "ui-test-save-conflict-copy-call-count"
        ]
        XCTAssertTrue(canonicalCallCount.waitForExistence(timeout: 4))
        XCTAssertTrue(conflictCopyCallCount.waitForExistence(timeout: 4))
        XCTAssertEqual(canonicalCallCount.label, "0")
        XCTAssertEqual(conflictCopyCallCount.label, "0")
        let status = app.staticTexts[
            "ui-test-draft-recovery-mutation-status"
        ]
        XCTAssertTrue(status.waitForExistence(timeout: 4))
        XCTAssertEqual(
            status.label,
            "This draft was discarded in another window. The save was blocked and the editor remains open."
        )

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertFalse(app.buttons["mobile-add-button"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.textFields["entry-title-field"].exists)
        XCTAssertTrue(entryBodyContains(latestBody, in: app, timeout: 8))
        XCTAssertEqual(canonicalCallCount.label, "0")
        XCTAssertEqual(conflictCopyCallCount.label, "0")
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        let relaunchedBody = focusEditableBodyField(in: app)
        XCTAssertEqual(relaunchedBody.value as? String, originalBody)
        XCTAssertFalse(entryBodyContains(suffix, in: app, timeout: 1))
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testDraftRecoveryPersistenceFailureKeepsDraftDirtyAndMakesNoCanonicalWrite() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_SAVE_FAILURE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let latestSuffix = " Recovery persistence failed before canonical save."
        let latestBody = originalBody + latestSuffix

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(latestSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()

        let saveState = identifiedElement("ui-test-editor-save-state", in: app)
        XCTAssertTrue(saveState.waitForExistence(timeout: 8))
        XCTAssertEqual(saveState.label, "Save failed")
        XCTAssertEqual(bodyField.value as? String, latestBody)
        let callCount = app.staticTexts["ui-test-save-entry-call-count"]
        XCTAssertTrue(callCount.waitForExistence(timeout: 4))
        XCTAssertEqual(callCount.label, "0")

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertFalse(app.buttons["mobile-add-button"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.textFields["entry-title-field"].exists)
        XCTAssertTrue(entryBodyContains(latestBody, in: app, timeout: 2))
        XCTAssertEqual(saveState.label, "Save failed")
        XCTAssertEqual(callCount.label, "0")
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_SAVE_FAILURE": "0"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let unchangedBodyField = focusEditableBodyField(in: app)
        XCTAssertEqual(unchangedBodyField.value as? String, originalBody)

        appendTextAndWaitForExactValue(latestSuffix, in: unchangedBodyField)
        let retrySaveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(retrySaveButton.waitForExistence(timeout: 4))
        retrySaveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let persistedBodyField = focusEditableBodyField(in: app)
        XCTAssertEqual(persistedBodyField.value as? String, latestBody)
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testRevertingToBaselineCannotResurrectOlderRecovery() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        let title = "Media filter visible"
        let temporarySuffix = " temporary recovery text"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        appendTextAndWaitForExactValue(temporarySuffix, in: titleField)

        // Recovery debounces at 250 ms while canonical autosave waits 900 ms.
        // Let B become durable, then revert to A before autosave can commit B.
        let firstRecoveryDeadline = Date().addingTimeInterval(0.7)
        while Date() < firstRecoveryDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        replaceTextAndWaitForExactValue(title, in: titleField)

        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 8))
        let saveState = identifiedElement("ui-test-editor-save-state", in: app)
        XCTAssertTrue(saveState.waitForExistence(timeout: 4))
        XCTAssertTrue(
            saveState.label.hasPrefix("Saved"),
            "Expected a saved terminal after reverting to baseline, got \(saveState.label)."
        )
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let relaunchedTitle = app.textFields["entry-title-field"]
        XCTAssertTrue(relaunchedTitle.waitForExistence(timeout: 8))
        XCTAssertEqual(relaunchedTitle.value as? String, title)
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testCleanBaselineMarkerNeverSilentlyOverwritesExternalRevision() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE_SUPERSEDED": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_BARRIER": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let localSuffix = " Local B is explicitly reverted to A."
        let externalBody = "External superseding revision B."
        let canonicalRowIdentifierSuffix =
            "lj-10000000-0000-4000-8000-000000000001"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(localSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            identifiedElement(
                "ui-test-pending-terminal-barrier-waiting",
                in: app
            ).waitForExistence(timeout: 8)
        )
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )

        bodyField.tap()
        replaceTextAndWaitForExactValue(originalBody, in: bodyField)
        let markerDeadline = Date().addingTimeInterval(0.8)
        while Date() < markerDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        var canonicalRow = app.buttons
            .matching(
                NSPredicate(
                    format: "identifier ENDSWITH %@",
                    canonicalRowIdentifierSuffix
                )
            )
            .firstMatch
        XCTAssertTrue(canonicalRow.waitForExistence(timeout: 8))
        canonicalRow.tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        XCTAssertTrue(editorBodyContains(externalBody, in: app, timeout: 8))
        let recoveryNotice = identifiedElement("draft-recovery-notice", in: app)
        XCTAssertTrue(recoveryNotice.waitForExistence(timeout: 8))
        XCTAssertFalse(editorBodyContains(originalBody, in: app, timeout: 1))

        let discard = app.buttons["draft-recovery-discard"]
        XCTAssertTrue(discard.waitForExistence(timeout: 4))
        discard.tap()
        // Discarding deletes the only copy, so it asks once more.
        XCTAssertTrue(recoveryNotice.exists)
        // An iPhone confirmation dialog can expose its button twice (sheet
        // and popover); either one confirms.
        let confirmDiscard = app.buttons
            .matching(identifier: "draft-recovery-discard-confirm")
            .firstMatch
        XCTAssertTrue(confirmDiscard.waitForExistence(timeout: 4))
        confirmDiscard.tap()
        XCTAssertTrue(recoveryNotice.waitForNonExistence(timeout: 8))
        XCTAssertTrue(editorBodyContains(externalBody, in: app, timeout: 4))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        canonicalRow = app.buttons
            .matching(
                NSPredicate(
                    format: "identifier ENDSWITH %@",
                    canonicalRowIdentifierSuffix
                )
            )
            .firstMatch
        XCTAssertTrue(canonicalRow.waitForExistence(timeout: 8))
        canonicalRow.tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        XCTAssertTrue(editorBodyContains(externalBody, in: app, timeout: 8))
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testRelaunchFinalizesRecoveryAlreadyIdenticalToCanonicalSave() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_REMOVE_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let savedSuffix = " Canonical saved before recovery cleanup."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(savedSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(originalBody + savedSuffix, in: app, timeout: 8))
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
    }

    @MainActor
    func testMalformedDraftRecoveryStoreDoesNotHideReadableJournal() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_LOAD_FAILURE": "1"
        ])
        let title = "Media filter visible"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(
            identifiedElement("draft-recovery-unavailable", in: app).waitForExistence(timeout: 6)
                || app.staticTexts["Local draft recovery unavailable"].waitForExistence(timeout: 6)
        )
    }

    @MainActor
    func testNewerDraftRetriesAfterEarlierPendingSaveIsRejected() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_SAVE_PENDING_REJECT": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Pending queue \(stamp)"
        let firstBody = "Pending first revision."
        let newerSuffix = " Newer queued revision."

        createTodayFromMobileAdd(in: app)
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)
        let bodyField = focusEditableBodyField(in: app)
        typeTextAndWaitForExactValue(firstBody, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        bodyField.tap()
        appendTextAndWaitForExactValue(newerSuffix, in: bodyField)

        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 16))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(firstBody + newerSuffix, in: app, timeout: 8))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testPendingConflictCopyBindsTerminalAndUpdatesOneCopyWithoutDuplicate() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING": "1"
        ])
        let title = "Media filter visible"
        let firstSuffix = " First conflict draft revision."
        let newerSuffix = " Newer text while copy confirmation waited."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(firstSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        bodyField.tap()
        appendTextAndWaitForExactValue(newerSuffix, in: bodyField)

        XCTAssertTrue(app.staticTexts["Edited on another device"].waitForExistence(timeout: 12))
        let settleDeadline = Date().addingTimeInterval(4)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < settleDeadline
        XCTAssertTrue(entryBodyContains(firstSuffix + newerSuffix, in: app, timeout: 4))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()

        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
    }

    @MainActor
    func testPendingSaveSupersededByExternalRevisionPreservesLocalDraftAsConflictCopy() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE_SUPERSEDED": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let localSuffix = " Pending local revision A."
        let externalBody = "External superseding revision B."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        bodyField.typeText(localSuffix)
        XCTAssertTrue(
            entryBodyContains(originalBody + localSuffix, in: app, timeout: 2)
        )
        XCTAssertTrue(
            waitForLabel(
                "Unsaved changes",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 2
            )
        )
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Conflict copy saved"))
                .firstMatch
                .waitForExistence(timeout: 12)
        )
        XCTAssertTrue(entryBodyContains(originalBody + localSuffix, in: app, timeout: 4))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExactStaticTextCount(2, label: title, in: app, timeout: 8))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
        var foundLocalCopy = false
        var foundExternalCanonical = false
        for index in 0..<2 {
            let row = app.staticTexts
                .matching(NSPredicate(format: "label == %@", title))
                .element(boundBy: index)
            XCTAssertTrue(row.waitForExistence(timeout: 4))
            row.tap()
            foundLocalCopy = foundLocalCopy
                || entryBodyContains(originalBody + localSuffix, in: app, timeout: 2)
            foundExternalCanonical = foundExternalCanonical
                || entryBodyContains(externalBody, in: app, timeout: 2)
            app.buttons["entry-close-button"].tap()
        }
        XCTAssertTrue(foundLocalCopy)
        XCTAssertTrue(foundExternalCanonical)
    }

    @MainActor
    func testDurableConflictCopyDoesNotBlockSelectingAnotherEntry() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE_SUPERSEDED": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1",
            "LOCALJOURNAL_UI_TEST_OTHER_ENTRY_TITLE": "Media filter hidden text"
        ])
        let title = "Media filter visible"
        let otherTitle = "Media filter hidden text"
        let otherBody = "This entry has no media refs and should not appear in Days With Media."
        let localSuffix = " Durable conflict copy can release selection."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(localSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Conflict copy saved"))
                .firstMatch
                .waitForExistence(timeout: 12)
        )

        let selectOther = app.buttons["ui-test-select-other-entry"]
        XCTAssertTrue(selectOther.waitForExistence(timeout: 4))
        selectOther.tap()
        waitForEditorTitle(otherTitle, in: app)
        let otherBodyField = focusEditableBodyField(in: app)
        XCTAssertEqual(otherBodyField.value as? String, otherBody)
    }

    @MainActor
    func testDurableConflictCopyRebindsAfterIsolatedRootSwitch() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_SAVE_SUPERSEDED": "1",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE": "1"
        ])
        let title = "Media filter visible"
        let localSuffix = " Durable copy before clone switch."
        let cloneSuffix = " Saved only after the clone root rebound."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        var bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(localSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Conflict copy saved"))
                .firstMatch
                .waitForExistence(timeout: 16)
        )

        let rootFence = app.buttons["ui-test-timeline-root-fence"]
        XCTAssertTrue(rootFence.waitForExistence(timeout: 4))
        rootFence.tap()
        XCTAssertTrue(rootFence.waitForNonExistence(timeout: 16))
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))

        bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(cloneSuffix, in: bodyField)
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        XCTAssertFalse(app.staticTexts["Save failed"].exists)
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))

        var foundCloneEdit = false
        let matchingRows = app.staticTexts.matching(
            NSPredicate(format: "label == %@", title)
        )
        for index in 0..<matchingRows.count {
            let row = matchingRows.element(boundBy: index)
            guard row.exists else { continue }
            row.tap()
            if entryBodyContains(cloneSuffix, in: app, timeout: 2) {
                foundCloneEdit = true
            }
            app.buttons["entry-close-button"].tap()
            if foundCloneEdit { break }
        }
        XCTAssertTrue(foundCloneEdit)
    }

    @MainActor
    func testRecoveredConflictCopyPendingRejectionKeepsCopyModeForNewerRetry() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING_TERMINAL": "rejected",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let firstSuffix = " Rejected recovery copy D1."
        let newerSuffix = " Newer D2 must remain a copy."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(firstSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        bodyField.tap()
        appendTextAndWaitForExactValue(newerSuffix, in: bodyField)
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Conflict copy saved"))
                .firstMatch
                .waitForExistence(timeout: 16)
        )
        XCTAssertTrue(entryBodyContains(firstSuffix + newerSuffix, in: app, timeout: 4))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExactStaticTextCount(2, label: title, in: app, timeout: 8))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
    }

    @MainActor
    func testRecoveredConflictCopyRecoveryRequiredKeepsCopyModeForExplicitRetry() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING_TERMINAL": "recoveryRequired",
            "LOCALJOURNAL_UI_TEST_PENDING_TERMINAL_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let firstSuffix = " Recovery-required copy D1."
        let newerSuffix = " Explicit retry D2 stays separate."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(firstSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        bodyField.tap()
        appendTextAndWaitForExactValue(newerSuffix, in: bodyField)
        XCTAssertTrue(app.staticTexts["Reload required"].waitForExistence(timeout: 8))
        saveButton.tap()
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Conflict copy saved"))
                .firstMatch
                .waitForExistence(timeout: 12)
        )
        XCTAssertTrue(entryBodyContains(firstSuffix + newerSuffix, in: app, timeout: 4))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExactStaticTextCount(2, label: title, in: app, timeout: 8))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
    }

    @MainActor
    func testStableConflictCopyRelaunchCleansRecoveryWithoutDuplicateAfterCleanupDelay() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING": "1",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_REMOVE_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let suffix = " Durable conflict copy before cleanup."
        let canonicalRowIdentifierSuffix =
            "lj-10000000-0000-4000-8000-000000000001"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(suffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            app.staticTexts
                .matching(NSPredicate(format: "label BEGINSWITH %@", "Your draft was saved as "))
                .firstMatch
                .waitForExistence(timeout: 12)
        )
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
        let canonicalRow = app.buttons
            .matching(
                NSPredicate(
                    format: "identifier ENDSWITH %@",
                    canonicalRowIdentifierSuffix
                )
            )
            .firstMatch
        XCTAssertTrue(canonicalRow.waitForExistence(timeout: 4))
        canonicalRow.tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        XCTAssertTrue(editorBodyContains(originalBody, in: app, timeout: 4))
        XCTAssertFalse(editorBodyContains(suffix, in: app, timeout: 1))
        XCTAssertFalse(identifiedElement("draft-recovery-notice", in: app).exists)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(waitForExactStaticTextCount(2, label: title, in: app, timeout: 8))
    }

    @MainActor
    func testDivergentStableConflictCopyIsNotOverwrittenWithoutKnownBase() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING": "1",
            "LOCALJOURNAL_UI_TEST_CONFLICT_COPY_PENDING_DELAY_MS": "8000",
            "LOCALJOURNAL_UI_TEST_DRAFT_RECOVERY_OBSERVABILITY": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let firstSuffix = " Stable conflict copy D1."
        let recoverySuffix = " Recovery record D2 must not overwrite it."
        let canonicalRowIdentifierSuffix =
            "lj-10000000-0000-4000-8000-000000000001"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(firstSuffix, in: bodyField)
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(
            waitForLabel(
                "Confirming save...",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 8
            )
        )
        let recoveryGenerations = app.staticTexts["ui-test-draft-recovery-generations"]
        XCTAssertTrue(recoveryGenerations.waitForExistence(timeout: 4))
        let initialRecoveryGeneration = draftRecoveryGenerations(in: recoveryGenerations)?.current ?? 0
        replaceTextAndWaitForExactValue(
            originalBody + firstSuffix + recoverySuffix,
            in: bodyField
        )
        XCTAssertTrue(
            waitForDurableDraftRecoveryAdvance(
                after: initialRecoveryGeneration,
                in: recoveryGenerations,
                timeout: 8
            )
        )
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
        let canonicalRow = app.buttons
            .matching(
                NSPredicate(
                    format: "identifier ENDSWITH %@",
                    canonicalRowIdentifierSuffix
                )
            )
            .firstMatch
        XCTAssertTrue(canonicalRow.waitForExistence(timeout: 4))
        canonicalRow.tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
        let notice = identifiedElement("draft-recovery-notice", in: app)
        XCTAssertTrue(notice.waitForExistence(timeout: 8))
        app.buttons["draft-recovery-restore-as-copy"].tap()
        XCTAssertTrue(editorBodyContains(firstSuffix + recoverySuffix, in: app, timeout: 6))
        _ = focusEditableBodyField(in: app)
        let retrySave = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(retrySave.waitForExistence(timeout: 4))
        retrySave.tap()
        XCTAssertTrue(app.staticTexts["Save failed"].waitForExistence(timeout: 8))
        XCTAssertTrue(editorBodyContains(firstSuffix + recoverySuffix, in: app, timeout: 4))
        app.terminate()

        app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 2)
        var durableD1Count = 0
        var foundOriginalCanonical = false
        var foundForbiddenD2 = false
        for isCanonical in [false, true] {
            let rowPredicate = isCanonical
                ? NSPredicate(
                    format: "identifier ENDSWITH %@",
                    canonicalRowIdentifierSuffix
                )
                : NSPredicate(
                    format: "label CONTAINS %@ AND NOT identifier ENDSWITH %@",
                    title,
                    canonicalRowIdentifierSuffix
                )
            let row = app.buttons.matching(rowPredicate).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 4))
            row.tap()
            let hasD1 = editorBodyContains(firstSuffix, in: app, timeout: 2)
            if hasD1 {
                durableD1Count += 1
            } else {
                foundOriginalCanonical = foundOriginalCanonical
                    || editorBodyContains(originalBody, in: app, timeout: 2)
            }
            foundForbiddenD2 = foundForbiddenD2
                || editorBodyContains(recoverySuffix, in: app, timeout: 1)
            app.buttons["entry-close-button"].tap()
        }
        XCTAssertEqual(durableD1Count, 1)
        XCTAssertTrue(foundOriginalCanonical)
        XCTAssertFalse(foundForbiddenD2)
    }

    @MainActor
    func testDelayedStarMutationStaysBoundToOriginalEntryAfterSelectionChanges() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1",
            "LOCALJOURNAL_UI_TEST_SELECTED_MUTATION_DELAY_MS": "900"
        ])
        let originalTitle = "Media filter visible"
        let otherTitle = "Media filter hidden text"

        XCTAssertTrue(app.staticTexts[originalTitle].waitForExistence(timeout: 12))
        openEntryFromList(title: originalTitle, in: app)
        let selectOther = app.buttons["ui-test-select-other-entry"]
        XCTAssertTrue(selectOther.waitForExistence(timeout: 4))
        app.buttons["entry-more-button"].tap()
        let star = app.buttons["entry-more-star"].exists
            ? app.buttons["entry-more-star"]
            : app.buttons["Star Entry"]
        XCTAssertTrue(star.waitForExistence(timeout: 4))
        star.tap()
        selectOther.tap()
        waitForEditorTitle(otherTitle, in: app)
        app.buttons["entry-close-button"].tap()

        openMobileMoreMenu(in: app)
        selectMobileMoreItem(
            identifier: "mobile-more-starred",
            expectedHeader: "Starred",
            in: app
        )
        XCTAssertTrue(app.staticTexts[originalTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[otherTitle].waitForNonExistence(timeout: 8))
        XCTAssertEqual(exactStaticTextCount(otherTitle, in: app), 0)
    }

    @MainActor
    func testTimelineIndexCannotWriteIntoCloneRootWithSameEntryID() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE": "1"
        ])
        let title = "Media filter visible"

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let fence = app.buttons["ui-test-timeline-root-fence"]
        XCTAssertTrue(fence.waitForExistence(timeout: 4))
        fence.tap()

        XCTAssertTrue(fence.waitForNonExistence(timeout: 16))
        assertEditorTitle(title, in: app)
        XCTAssertFalse(
            app.buttons[
                "entry-body-media-remove-ui-test-timeline-root-fence"
            ].exists
        )
        let removeButtons = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "entry-body-media-remove-"
            )
        )
        XCTAssertEqual(removeButtons.count, 1)
    }

    @MainActor
    func testRootTransitionAbortsWhenDraftBecomesDirtyDuringCandidateLoad() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_TIMELINE_ROOT_FENCE": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_TRANSITION_LOAD_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let dirtySuffix = " Typed while the clone candidate was loading."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let generation = app.staticTexts[
            "ui-test-timeline-root-session-generation"
        ]
        XCTAssertTrue(generation.waitForExistence(timeout: 4))
        let originalGeneration = generation.label
        let rootFence = app.buttons["ui-test-timeline-root-fence"]
        XCTAssertTrue(rootFence.waitForExistence(timeout: 4))
        rootFence.tap()

        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(dirtySuffix, in: bodyField)
        let transitionDeadline = Date().addingTimeInterval(3)
        while Date() < transitionDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }

        XCTAssertTrue(generation.waitForExistence(timeout: 20))
        XCTAssertEqual(generation.label, originalGeneration)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(
            entryBodyContains(originalBody + dirtySuffix, in: app, timeout: 4)
        )
        XCTAssertTrue(rootFence.exists)

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        XCTAssertFalse(app.staticTexts["Save failed"].exists)
    }

    @MainActor
    func testDirtyTextPreventsMediaMutationUntilSaveWithoutCreatingConflict() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter visible"
        let originalBody = "This entry has media refs and should appear in Days With Media."
        let dirtySuffix = " Text revision saved before media mutation."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(dirtySuffix, in: bodyField)
        let removeButtons = app.buttons.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "entry-body-media-remove-"
            )
        )
        let remove = removeButtons.firstMatch
        // The control stays in place but must not mutate
        // media under unsaved text; it explains instead.
        XCTAssertTrue(remove.waitForExistence(timeout: 4))
        let mediaCountBeforeSave = removeButtons.count
        remove.tap()
        sleep(1)
        XCTAssertEqual(
            removeButtons.count,
            mediaCountBeforeSave,
            "Dirty editor text must not let media change until the draft is saved."
        )

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        XCTAssertTrue(remove.waitForExistence(timeout: 6))
        remove.tap()
        XCTAssertTrue(waitForCount(removeButtons, toEqual: mediaCountBeforeSave - 1, timeout: 8))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(originalBody + dirtySuffix, in: app, timeout: 8))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testRemovingPhotoWhileWritingIsStartingHidesItAtOnceAndQueuesIt() throws {
        let title = "Media filter visible"
        let seed = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1"
        ])
        XCTAssertTrue(seed.staticTexts[title].waitForExistence(timeout: 12))
        seed.terminate()

        // Writing never becomes ready here, like the first minute after a launch.
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_KEEP_PRODUCTION_ACCESS_READ_ONLY": "1"
        ])
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let removeButtons = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "entry-body-media-remove-")
        )
        let remove = removeButtons.firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 6))
        let before = removeButtons.count
        remove.tap()
        XCTAssertTrue(
            waitForCount(removeButtons, toEqual: before - 1, timeout: 4),
            "The photo must disappear at once instead of the tap being refused"
        )
        let notice = app.staticTexts["app-user-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.contains("Removing once iCloud is ready"))
    }

    @MainActor
    func testMetadataMutationRechecksDirtyDraftAfterAdmissionSuspension() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_METADATA_ADMISSION_BARRIER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1"
        ])
        let title = "Media filter visible"
        let dirtySuffix = " Draft became dirty while metadata waited."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        app.buttons["entry-more-button"].tap()
        let star = app.buttons["entry-more-star"].exists
            ? app.buttons["entry-more-star"]
            : app.buttons["Star Entry"]
        XCTAssertTrue(star.waitForExistence(timeout: 4))
        star.tap()
        XCTAssertTrue(
            app.staticTexts["ui-test-metadata-admission-waiting"]
                .waitForExistence(timeout: 8)
        )
        let bodyField = focusEditableBodyField(in: app)
        appendTextAndWaitForExactValue(dirtySuffix, in: bodyField)
        let release = app.buttons["ui-test-release-metadata-admission"]
        XCTAssertTrue(release.waitForExistence(timeout: 4))
        release.tap()
        XCTAssertTrue(
            app.staticTexts["ui-test-metadata-admission-rejected"]
                .waitForExistence(timeout: 8)
        )
        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()

        openMobileMoreMenu(in: app)
        let starredFilter = app.buttons["mobile-more-starred"]
        XCTAssertTrue(starredFilter.waitForExistence(timeout: 4))
        starredFilter.tap()
        let starredHeader = app.staticTexts["mobile-header-title"]
        XCTAssertTrue(starredHeader.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForLabel("Starred", in: starredHeader, timeout: 4))
        XCTAssertTrue(app.staticTexts[title].waitForNonExistence(timeout: 6))

        openMobileMoreMenu(in: app)
        let allEntries = app.buttons["mobile-more-all-entries"]
        XCTAssertTrue(allEntries.waitForExistence(timeout: 4))
        allEntries.tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
    }

    @MainActor
    func testDirtyDraftSurvivesRootCloseDrainTimeoutAndCanBeSavedAfterReopen() throws {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT": "1"
        ])
        let stamp = UUID().uuidString.prefix(8)
        let title = "Close timeout \(stamp)"
        let originalBody = "Persisted before the simulated disconnect."
        let dirtySuffix = " Dirty text must survive the failed close."

        createEntry(title: title, body: originalBody, in: app)
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        replaceTextAndWaitForExactValue(
            originalBody + dirtySuffix,
            in: bodyField
        )
        let forceTimeout = app.buttons["ui-test-force-root-close-timeout"]
        XCTAssertTrue(forceTimeout.waitForExistence(timeout: 4))
        let generation = app.staticTexts["ui-test-root-session-generation"]
        XCTAssertTrue(generation.waitForExistence(timeout: 4))
        let generationBeforeClose = generation.label
        forceTimeout.tap()

        let timeoutDeadline = Date().addingTimeInterval(3)
        repeat {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < timeoutDeadline
        XCTAssertEqual(generation.label, generationBeforeClose)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(entryBodyContains(originalBody + dirtySuffix, in: app, timeout: 12))

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        XCTAssertEqual(exactStaticTextCount(title, in: app), 1)
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(entryBodyContains(originalBody + dirtySuffix, in: app, timeout: 8))
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testCleanDraftBecomingDirtyDuringRootCloseDrainSurvivesAndCanBeSaved()
        throws
    {
        var app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT": "1",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_TIMEOUT_MS": "10000",
            "LOCALJOURNAL_UI_TEST_ROOT_CLOSE_HELD_ADMISSION_DELAY_MS": "8000"
        ])
        let title = "Media filter visible"
        let originalBody =
            "This entry has media refs and should appear in Days With Media."
        let drainingSuffix = " 917204."

        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        let bodyField = focusEditableBodyField(in: app)
        XCTAssertEqual(bodyField.value as? String, originalBody)

        let forceClose = app.buttons["ui-test-force-root-close-timeout"]
        let generation = app.staticTexts["ui-test-root-session-generation"]
        XCTAssertTrue(forceClose.waitForExistence(timeout: 4))
        XCTAssertTrue(generation.waitForExistence(timeout: 4))
        let generationBeforeClose = generation.label
        XCTAssertFalse(generationBeforeClose.isEmpty)
        forceClose.tap()

        let fenceDeadline = Date().addingTimeInterval(3)
        repeat {
            if generation.exists,
               generation.label != generationBeforeClose {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < fenceDeadline
        XCTAssertNotEqual(generation.label, generationBeforeClose)

        let drainingBodyField = focusEditableBodyField(in: app, timeout: 2)
        drainingBodyField.typeText(drainingSuffix)
        XCTAssertTrue(
            editorBodyContains(
                originalBody + drainingSuffix,
                in: app,
                timeout: 2
            )
        )
        XCTAssertTrue(
            waitForLabel(
                "Unsaved changes",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 2
            ),
            "Lifecycle state: \(identifiedElement("ui-test-editor-lifecycle-state", in: app).label)"
        )

        let closeDeadline = Date().addingTimeInterval(12)
        repeat {
            if generation.exists,
               generation.label == generationBeforeClose {
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < closeDeadline
        XCTAssertEqual(generation.label, generationBeforeClose)
        assertEditorTitle(title, in: app)
        XCTAssertTrue(
            editorBodyContains(
                originalBody + drainingSuffix,
                in: app,
                timeout: 4
            )
        )

        let saveButton = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(saveButton.waitForExistence(timeout: 4))
        XCTAssertTrue(saveButton.isEnabled)
        saveButton.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))
        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 8))
        app.terminate()

        app = launchApp()
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 12))
        openEntryFromList(title: title, in: app)
        XCTAssertTrue(
            entryBodyContains(
                originalBody + drainingSuffix,
                in: app,
                timeout: 8
            )
        )
        XCTAssertFalse(app.staticTexts["Edited on another device"].exists)
    }

    @MainActor
    func testDirtyDraftRejectsOtherEntrySelectionUntilExplicitSave() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1"
        ])
        let firstTitle = "Media filter visible"
        let otherTitle = "Media filter hidden text"
        let firstBody = "This entry has media refs and should appear in Days With Media."
        let otherBody = "This entry has no media refs and should not appear in Days With Media."
        let dirtySuffix = " Runtime dirty selection guard."

        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts[otherTitle].waitForExistence(timeout: 12))
        openEntryFromList(title: firstTitle, in: app)
        assertEditorTitle(firstTitle, in: app)
        let selectOther = app.buttons["ui-test-select-other-entry"]
        XCTAssertTrue(selectOther.waitForExistence(timeout: 4))
        XCTAssertTrue(entryBodyContains(firstBody, in: app, timeout: 8))

        let bodyField = focusEditableBodyField(in: app)
        replaceTextAndWaitForExactValue(firstBody + dirtySuffix, in: bodyField)
        selectOther.tap()

        // The normal selection path must reject while the editor is dirty and
        // leave the mounted draft untouched.
        assertEditorTitle(firstTitle, in: app)
        XCTAssertTrue(entryBodyContains(firstBody + dirtySuffix, in: app, timeout: 4))

        let explicitSave = app.buttons["entry-keyboard-save"]
        XCTAssertTrue(explicitSave.waitForExistence(timeout: 4))
        explicitSave.tap()
        XCTAssertTrue(waitForAutosaveToSettle(in: app, timeout: 12))

        selectOther.tap()
        waitForEditorTitle(otherTitle, in: app)
        XCTAssertTrue(entryBodyContains(otherBody, in: app, timeout: 8))

        dismissEditorKeyboardIfNeeded(in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[otherTitle].waitForExistence(timeout: 8))

        openEntryFromList(title: firstTitle, in: app)
        XCTAssertTrue(entryBodyContains(firstBody + dirtySuffix, in: app, timeout: 8))
        app.buttons["entry-close-button"].tap()
        openEntryFromList(title: otherTitle, in: app)
        XCTAssertTrue(entryBodyContains(otherBody, in: app, timeout: 8))
    }

    @MainActor
    func testStaleNativeBodyCallbackCannotOverwriteNewlySelectedEntryDraft()
        throws
    {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOSAVE": "1",
            "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE": "1",
            "LOCALJOURNAL_UI_TEST_STALE_NATIVE_CALLBACK": "1"
        ])
        let firstTitle = "Media filter visible"
        let otherTitle = "Media filter hidden text"
        let otherBody =
            "This entry has no media refs and should not appear in Days With Media."
        let staleSuffix = " 482019."

        XCTAssertTrue(app.staticTexts[firstTitle].waitForExistence(timeout: 12))
        openEntryFromList(title: firstTitle, in: app)
        let capture = app.buttons["ui-test-capture-stale-body-binding"]
        XCTAssertTrue(capture.waitForExistence(timeout: 4))
        capture.tap()

        let selectOther = app.buttons["ui-test-select-other-entry"]
        XCTAssertTrue(selectOther.waitForExistence(timeout: 4))
        selectOther.tap()
        waitForEditorTitle(otherTitle, in: app)
        XCTAssertTrue(editorBodyContains(otherBody, in: app, timeout: 8))

        let fire = app.buttons["ui-test-fire-stale-body-callback"]
        XCTAssertTrue(fire.waitForExistence(timeout: 4))
        fire.tap()

        assertEditorTitle(otherTitle, in: app)
        XCTAssertTrue(editorBodyContains(otherBody, in: app, timeout: 4))
        XCTAssertFalse(editorBodyContains(staleSuffix, in: app, timeout: 1))
        XCTAssertTrue(
            waitForLabel(
                "Saved",
                in: identifiedElement("ui-test-editor-save-state", in: app),
                timeout: 2
            )
        )
    }

    @MainActor
    func testMobileVideoPreviewShowsVisibleSpeedControls() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_VIDEO_PREVIEW": "1"
        ])

        XCTAssertTrue(identifiedElement("video-preview-persistent-controls", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(identifiedElement("video-preview-speed-segments", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["倍速"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.buttons["video-preview-speed-0-5x"].exists)
        XCTAssertTrue(app.buttons["video-preview-speed-1x"].exists)
        XCTAssertTrue(app.buttons["video-preview-speed-1-5x"].exists)
        XCTAssertTrue(app.buttons["video-preview-speed-2x"].exists)
        XCTAssertTrue(app.buttons["video-preview-speed-3x"].exists)

        XCTAssertFalse(identifiedElement("video-preview-header-speed-row", in: app).exists)
        XCTAssertFalse(identifiedElement("video-preview-top-speed-row", in: app).exists)
        XCTAssertFalse(identifiedElement("video-preview-footer-speed-row", in: app).exists)

        app.buttons["video-preview-speed-2x"].tap()
        XCTAssertTrue(app.buttons["video-preview-speed-2x"].exists)
    }

    @MainActor
    func testMobileMediaPreviewStoriesControlsExposeTapZonesWithoutUnsafeEntryMutation() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_VIDEO_PREVIEW": "1"
        ])

        XCTAssertTrue(app.buttons["media-preview-back-to-entry"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["media-preview-add-to-entry"].exists)
        XCTAssertFalse(app.buttons["media-preview-remove-from-entry"].exists)
        XCTAssertFalse(app.buttons["media-preview-restore-to-entry"].exists)
        XCTAssertTrue(identifiedElement("media-preview-native-pager", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(identifiedElement("media-preview-tap-previous", in: app).waitForExistence(timeout: 4))
        XCTAssertTrue(identifiedElement("media-preview-tap-next", in: app).waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["Close"].exists)

        let position = identifiedElement("media-preview-position", in: app)
        XCTAssertEqual(position.label, "1/2")
        identifiedElement("media-preview-tap-next", in: app).tap()
        let movedForward = NSPredicate(format: "label == %@", "2/2")
        expectation(for: movedForward, evaluatedWith: position)
        waitForExpectations(timeout: 4)
        app.buttons["media-preview-previous"].tap()
        let movedBack = NSPredicate(format: "label == %@", "1/2")
        expectation(for: movedBack, evaluatedWith: position)
        waitForExpectations(timeout: 4)

        let pager = identifiedElement("media-preview-native-pager", in: app)
        pager.swipeLeft(velocity: .fast)
        expectation(for: movedForward, evaluatedWith: position)
        waitForExpectations(timeout: 4)
        pager.swipeRight(velocity: .fast)
        expectation(for: movedBack, evaluatedWith: position)
        waitForExpectations(timeout: 4)
    }

    @MainActor
    func testMobilePhotoPreviewZoomSuspendsPagingUntilReset() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_VIDEO_PREVIEW": "1",
            "LOCALJOURNAL_UI_TEST_MEDIA_ZOOM": "1"
        ])

        XCTAssertTrue(app.buttons["media-preview-back-to-entry"].waitForExistence(timeout: 8))
        let position = identifiedElement("media-preview-position", in: app)
        XCTAssertTrue(position.waitForExistence(timeout: 4))
        XCTAssertEqual(position.label, "1/2")

        app.buttons["media-preview-next"].tap()
        XCTAssertTrue(waitForLabel("2/2", in: position, timeout: 4))

        let zoomIn = app.buttons["media-preview-zoom-in"]
        let reset = app.buttons["media-preview-zoom-reset"]
        XCTAssertTrue(zoomIn.waitForExistence(timeout: 4))
        XCTAssertTrue(reset.waitForExistence(timeout: 4))
        XCTAssertEqual(reset.value as? String, "100 percent")

        zoomIn.tap()
        XCTAssertTrue(
            waitForValue("200 percent", in: reset, timeout: 4),
            "The explicit zoom control must enlarge the photo."
        )

        let pager = identifiedElement("media-preview-native-pager", in: app)
        pager.swipeRight(velocity: .fast)
        XCTAssertEqual(
            position.label,
            "2/2",
            "Paging must stay suspended while the photo is zoomed."
        )

        reset.tap()
        XCTAssertTrue(waitForValue("100 percent", in: reset, timeout: 4))
        pager.swipeRight(velocity: .fast)
        XCTAssertTrue(waitForLabel("1/2", in: position, timeout: 4))
    }

    @MainActor
    func testForegroundResumePreservesMountedMediaOnlyEntry() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_FOREGROUND_MEDIA_ONLY": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1"
        ])

        let row = app.buttons.matching(
            NSPredicate(
                format: "identifier ENDSWITH %@",
                "10000000-0000-4000-8000-000000000006"
            )
        ).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 12))
        row.tap()

        let dateButton = app.buttons["entry-date-button"]
        let mediaBlock = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(dateButton.waitForExistence(timeout: 8))
        XCTAssertTrue(mediaBlock.waitForExistence(timeout: 8))
        XCTAssertEqual(mediaBlock.label, "1 media")
        let mountedDate = dateButton.value as? String

        XCUIDevice.shared.press(.home)
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        app.activate()

        XCTAssertTrue(dateButton.waitForExistence(timeout: 8))
        XCTAssertEqual(dateButton.value as? String, mountedDate)
        XCTAssertTrue(mediaBlock.waitForExistence(timeout: 8))
        XCTAssertEqual(
            mediaBlock.label,
            "1 media",
            "Foreground refresh must not replace a mounted media-only entry with Today."
        )
    }

    @MainActor
    func testMobileCanonicalMediaPreviewRemoveAndRestoreCommit() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_FILTER": "1",
            "LOCALJOURNAL_UI_TEST_DISABLE_AUTOMATIC_TIMELINE_MEDIA_INDEX": "1",
            "LOCALJOURNAL_UI_TEST_MEDIA_PREVIEW_SEQUENCE": "1",
            "LOCALJOURNAL_UI_TEST_DIRTY_SELECTION": "1",
            "LOCALJOURNAL_UI_TEST_OTHER_ENTRY_TITLE": "Media filter hidden text"
        ])

        openEntryFromList(title: "Media filter visible", in: app)
        let mediaBlock = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(mediaBlock.waitForExistence(timeout: 8))
        XCTAssertEqual(mediaBlock.label, "2 media")
        mediaBlock.tap()

        let remove = app.buttons["media-preview-remove-from-entry"]
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        XCTAssertTrue(remove.isEnabled)
        let position = identifiedElement("media-preview-position", in: app)
        XCTAssertTrue(position.waitForExistence(timeout: 4))
        let initialPosition = position.label

        // The full-screen presentation remains alive while the underlying
        // editor selection changes. Its entry actions must stay bound to the
        // entry that opened the preview, not the newly selected entry.
        let selectOther = app.buttons["ui-test-preview-select-other-entry"]
        XCTAssertTrue(selectOther.waitForExistence(timeout: 4))
        selectOther.tap()
        XCTAssertTrue(remove.waitForExistence(timeout: 4))
        XCTAssertFalse(app.buttons["media-preview-add-to-entry"].exists)
        remove.tap()

        let undo = app.buttons["media-preview-undo-remove"]
        XCTAssertTrue(undo.waitForExistence(timeout: 6))
        XCTAssertTrue(waitForLabel("1/1", in: position, timeout: 6))
        XCTAssertTrue(remove.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["media-preview-restore-to-entry"].exists)
        undo.tap()
        XCTAssertTrue(remove.waitForExistence(timeout: 8))
        XCTAssertTrue(
            waitForLabel(initialPosition, in: position, timeout: 6),
            "Undo must restore the removed item to its original sequence position."
        )

        // Removing the restored item must advance to the remaining item. A
        // final removal closes the preview, and both commits must still apply
        // to the frozen entry even though another editor is mounted behind it.
        remove.tap()
        XCTAssertTrue(waitForLabel("1/1", in: position, timeout: 6))
        XCTAssertTrue(remove.waitForExistence(timeout: 6))
        remove.tap()
        XCTAssertTrue(
            app.buttons["media-preview-back-to-entry"]
                .waitForNonExistence(timeout: 8)
        )
        assertEditorTitle("Media filter hidden text", in: app)
        app.buttons["entry-close-button"].tap()
        openEntryFromList(title: "Media filter visible", in: app)
        XCTAssertFalse(
            identifiedElement("entry-body-media-block", in: app)
                .waitForExistence(timeout: 2),
            "The frozen source entry must have no visible media after both removals."
        )
    }

    @MainActor
    func testMobileEntryMediaUsesInlinePagination() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ENTRY_MEDIA_PAGING": "1"
        ])

        let block = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(block.waitForExistence(timeout: 8))
        XCTAssertEqual(block.label, "65 media")
        XCTAssertFalse(app.buttons["entry-body-media-next-page"].exists)
        XCTAssertFalse(app.staticTexts["entry-body-media-page-summary"].exists)

        let first = identifiedElement(
            "entry-body-media-cell-ui-test-entry-media-0",
            in: app
        )
        let last = identifiedElement(
            "entry-body-media-cell-ui-test-entry-media-64",
            in: app
        )
        XCTAssertTrue(first.waitForExistence(timeout: 6))
        XCTAssertFalse(last.exists, "The editor must not instantiate all 65 thumbnails at once")
        XCTAssertNotEqual(
            block.value as? String,
            "65 loaded",
            "The editor must start from a bounded thumbnail window"
        )

        let scroll = app.scrollViews.firstMatch
        XCTAssertTrue(scroll.waitForExistence(timeout: 4))
        let firstY = first.frame.minY
        scroll.swipeUp(velocity: .fast)
        XCTAssertLessThan(first.frame.minY, firstY, "The first swipe must move the editor")

        for _ in 0..<30 where (block.value as? String) != "65 loaded" {
            scroll.swipeUp(velocity: .fast)
        }
        let allMediaLoaded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "65 loaded"),
            object: block
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [allMediaLoaded], timeout: 6),
            .completed,
            "Continuous scrolling should progressively admit every media item"
        )
    }

    @MainActor
    func testMobileEntryMediaKeepsRemoveControlsInsideMixedAspectTiles() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_ENTRY_MEDIA_ASPECTS": "1"
        ])

        let block = identifiedElement("entry-body-media-block", in: app)
        XCTAssertTrue(block.waitForExistence(timeout: 8))
        let lastRemoved = app.staticTexts["entry-body-media-last-removed"]
        XCTAssertTrue(lastRemoved.waitForExistence(timeout: 4))

        let keys = [
            "ui-test-entry-aspect-near-square",
            "ui-test-entry-aspect-portrait",
            "ui-test-entry-aspect-landscape"
        ]
        for key in keys {
            let cell = app.descendants(matching: .any)["entry-body-media-cell-\(key)"]
            let button = app.buttons["entry-body-media-remove-\(key)"]
            XCTAssertTrue(cell.waitForExistence(timeout: 4), "Missing media cell for \(key)")
            XCTAssertTrue(button.waitForExistence(timeout: 4), "Missing remove control for \(key)")
            XCTAssertTrue(
                hasVisibleTopTrailingRemoveBadge(in: cell.screenshot()),
                "Remove control is not visibly contained for \(key)"
            )
            XCTAssertTrue(button.isHittable, "Remove control is clipped for \(key)")
            XCTAssertTrue(cell.frame.contains(button.frame), "Remove control escaped its cell for \(key)")
            button.tap()
            XCTAssertTrue(waitForLabel(key, in: lastRemoved, timeout: 2), "Remove action did not fire for \(key)")
        }
    }

    @MainActor
    func testMobileMediaGridCanAddRemoveAndRestoreRefs() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_GRID": "1"
        ])

        let firstTile = app.buttons["media-tile-ui-test-media-grid-0"]
        XCTAssertTrue(firstTile.waitForExistence(timeout: 8))
        firstTile.tap()

        let addButton = app.buttons["media-add-other-date-to-entry"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 4))
        XCTAssertTrue(addButton.isEnabled)
        addButton.tap()

        let addedCount = app.staticTexts["media-grid-added-count"]
        XCTAssertTrue(addedCount.waitForExistence(timeout: 4))
        XCTAssertTrue(addedCount.label.contains("Added 1"))

        app.buttons["media-grid-show-manage-mode"].tap()
        XCTAssertTrue(app.buttons["media-remove-shown"].waitForExistence(timeout: 4))
        app.buttons["media-remove-shown"].tap()

        let showRemoved = app.buttons["media-bottom-show-removed"]
        XCTAssertTrue(showRemoved.waitForExistence(timeout: 4))
        showRemoved.tap()

        let restoreButton = app.buttons["media-restore-selected"]
        XCTAssertTrue(restoreButton.waitForExistence(timeout: 4))
        XCTAssertTrue(restoreButton.isEnabled)
        restoreButton.tap()
        XCTAssertTrue(app.staticTexts["No removed media"].waitForExistence(timeout: 4))
    }

    @MainActor
    func testMobileMediaGridRemoveMissingUsesManageMutationPath() throws {
        let app = launchApp(additionalEnvironment: [
            "LOCALJOURNAL_UI_TEST_MEDIA_GRID": "1"
        ])

        app.buttons["media-grid-show-manage-mode"].tap()
        let removeMissing = app.buttons["media-remove-missing"]
        XCTAssertTrue(removeMissing.waitForExistence(timeout: 8))
        XCTAssertTrue(removeMissing.isEnabled)

        removeMissing.tap()

        XCTAssertTrue(
            removeMissing.waitForNonExistence(timeout: 4),
            "Remove Missing must use the grid's remove callback so the reference enters Removed"
        )
        XCTAssertTrue(
            app.buttons["media-bottom-show-removed"].waitForExistence(timeout: 4)
        )
    }

    private func waitForCount(
        _ query: XCUIElementQuery,
        toEqual expected: Int,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if query.count == expected { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return query.count == expected
    }

    @MainActor
    private func launchApp(additionalEnvironment: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = journalRootSuffix
        app.launchEnvironment[
            "LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"
        ] = journalRootOwnershipToken
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        // iPhone intentionally has no persistent editor footer. Exercise the
        // same DraftSaveState through the existing UI-test-only accessibility
        // probe instead of depending on the macOS-only `entry-save-state`.
        app.launchEnvironment[
            "LOCALJOURNAL_UI_TEST_EXPOSE_EDITOR_SAVE_STATE"
        ] = "1"
        // The dedicated UI-test host intentionally has no Photos usage
        // description or iCloud entitlement. Keep every UI test isolated from
        // the real Photos database; media scenarios supply synthetic refs.
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        for (key, value) in additionalEnvironment {
            app.launchEnvironment[key] = value
        }
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) {
            XCTAssertTrue(
                loading.waitForNonExistence(timeout: 90),
                "LocalJournal did not leave its loading shell"
            )
        }
        return app
    }

    private func expectedHeaderCreationTimes(
        from start: Date,
        through end: Date
    ) -> Set<String> {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "HH:mm"
        return expectedMinuteDates(
            from: start,
            through: end
        ).reduce(into: Set<String>()) {
            $0.insert(formatter.string(from: $1))
        }
    }

    private func expectedRowCreationTimes(
        from start: Date,
        through end: Date
    ) -> Set<String> {
        expectedMinuteDates(
            from: start,
            through: end
        ).reduce(into: Set<String>()) {
            $0.insert("· \($1.formatted(date: .omitted, time: .shortened))")
        }
    }

    private func expectedMinuteDates(
        from start: Date,
        through end: Date
    ) -> [Date] {
        var dates: [Date] = []
        var cursor = start
        let inclusiveEnd = max(end, start).addingTimeInterval(60)
        while cursor <= inclusiveEnd {
            dates.append(cursor)
            cursor = cursor.addingTimeInterval(60)
        }
        return dates
    }

    @MainActor
    private func identifiedElement(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(identifier: identifier)
            .firstMatch
    }

    @MainActor
    private func appendTextAndWaitForExactValue(
        _ suffix: String,
        in element: XCUIElement,
        timeout: TimeInterval = 4
    ) {
        let existing = element.value as? String ?? ""
        let expected = existing + suffix
        element.typeText(suffix)
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.value as? String == expected {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        replaceTextAndWaitForExactValue(expected, in: element, timeout: timeout)
    }

    @MainActor
    private func replaceText(
        in element: XCUIElement,
        with replacement: String
    ) {
        element.tap()
        element.typeKey("a", modifierFlags: .command)
        element.typeText(replacement)
        guard element.value as? String != replacement else { return }

        // iOS 27 can occasionally drop Command-A while the software keyboard
        // is transitioning. The first attempt leaves the caret at the end, so
        // clear the observed value deterministically before retrying once.
        let observed = element.value as? String ?? ""
        if !observed.isEmpty {
            element.typeText(
                String(
                    repeating: XCUIKeyboardKey.delete.rawValue,
                    count: observed.count
                )
            )
        }
        element.typeText(replacement)
    }

    @MainActor
    private func replaceTextAndWaitForExactValue(
        _ text: String,
        in element: XCUIElement,
        timeout: TimeInterval = 4
    ) {
        for _ in 0..<3 {
            replaceText(in: element, with: text)
            let deadline = Date().addingTimeInterval(timeout)
            repeat {
                if element.value as? String == text {
                    return
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            } while Date() < deadline
        }
        XCTAssertEqual(element.value as? String, text)
    }

    @MainActor
    private func typeTextAndWaitForExactValue(
        _ text: String,
        in element: XCUIElement,
        timeout: TimeInterval = 4
    ) {
        for attempt in 0..<3 {
            if attempt == 0 {
                element.typeText(text)
            } else {
                replaceText(in: element, with: text)
            }
            let deadline = Date().addingTimeInterval(timeout)
            repeat {
                if element.value as? String == text {
                    return
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            } while Date() < deadline
        }
        XCTAssertEqual(element.value as? String, text)
    }

    @MainActor
    private func createTodayFromMobileAdd(in app: XCUIApplication) {
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        app.buttons["mobile-add-button"].tap()

        let createToday = firstExistingButton(
            identifiers: ["new-entry-create-today", "Create Today"],
            labelContains: "Create Today",
            in: app,
            timeout: 8
        )
        XCTAssertTrue(createToday.exists, app.debugDescription)
        createToday.tap()
    }

    @MainActor
    private func firstExistingButton(
        identifiers: [String],
        labelContains: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        let containingPredicate = NSPredicate(format: "label CONTAINS %@", labelContains)
        repeat {
            for identifier in identifiers {
                let button = app.buttons[identifier]
                if button.exists {
                    return button
                }
            }
            let containingButton = app.buttons.containing(containingPredicate).firstMatch
            if containingButton.exists {
                return containingButton
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline

        return app.buttons[identifiers.first ?? labelContains]
    }

    @MainActor
    private func createEntry(title: String, body: String, in app: XCUIApplication) {
        createTodayFromMobileAdd(in: app)

        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        titleField.tap()
        typeTextAndWaitForExactValue(title, in: titleField)

        let bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: 4))
        bodyField.tap()
        typeTextAndWaitForExactValue(body, in: bodyField)

        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(app.buttons["mobile-add-button"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 16))
    }

    @MainActor
    private func openEntryTools(in app: XCUIApplication) {
        let moreButton = app.buttons["entry-more-button"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 8))
        moreButton.tap()

        let entryToolsButton = app.buttons["entry-more-entry-tools"].exists
            ? app.buttons["entry-more-entry-tools"]
            : app.buttons["Entry Tools"]
        XCTAssertTrue(entryToolsButton.waitForExistence(timeout: 4))
        entryToolsButton.tap()
        XCTAssertTrue(identifiedElement("entry-tools-sheet", in: app).waitForExistence(timeout: 6) || app.staticTexts["Entry Tools"].waitForExistence(timeout: 6))
    }

    @MainActor
    private func openMediaTools(in app: XCUIApplication) {
        let moreButton = app.buttons["entry-more-button"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 8))
        moreButton.tap()

        let mediaButton = app.buttons["entry-more-media"].exists
            ? app.buttons["entry-more-media"]
            : app.buttons["Media"]
        XCTAssertTrue(mediaButton.waitForExistence(timeout: 4))
        XCTAssertTrue(mediaButton.isEnabled)
        mediaButton.tap()
    }

    @MainActor
    private func openEntryFromList(title: String, in app: XCUIApplication) {
        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 16))
        titleLabel.tap()
        XCTAssertTrue(app.textFields["entry-title-field"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func assertEditorTitle(_ expectedTitle: String, in app: XCUIApplication) {
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        XCTAssertEqual(titleField.value as? String, expectedTitle)
    }

    @MainActor
    private func waitForEditorTitle(_ expectedTitle: String, in app: XCUIApplication) {
        let titleField = app.textFields["entry-title-field"]
        XCTAssertTrue(titleField.waitForExistence(timeout: 8))
        let deadline = Date().addingTimeInterval(8)
        repeat {
            if titleField.value as? String == expectedTitle {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        XCTAssertEqual(titleField.value as? String, expectedTitle)
    }

    @MainActor
    private func waitForAutosaveToSettle(
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(timeout)
        var observedBusyState = false
        repeat {
            let saveState = identifiedElement(
                "ui-test-editor-save-state",
                in: app
            )
            let isBusy = saveState.exists && [
                "Unsaved changes",
                "Saving...",
                "Confirming save...",
            ].contains(saveState.label)
            observedBusyState = observedBusyState || isBusy
            if !isBusy,
               observedBusyState || Date().timeIntervalSince(startedAt) >= 1.8 {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    @MainActor
    private func dismissEditorKeyboardIfNeeded(in app: XCUIApplication) {
        let done = app.buttons["entry-keyboard-done"]
        if done.waitForExistence(timeout: 2) {
            done.tap()
        }
    }

    @MainActor
    private func exactStaticTextCount(_ label: String, in app: XCUIApplication) -> Int {
        app.staticTexts.matching(NSPredicate(format: "label == %@", label)).count
    }

    @MainActor
    private func waitForExactStaticTextCount(
        _ expectedCount: Int,
        label: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if exactStaticTextCount(label, in: app) == expectedCount {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return exactStaticTextCount(label, in: app) == expectedCount
    }

    @MainActor
    private func waitForLabel(_ expectedLabel: String, in element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.label == expectedLabel {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return element.label == expectedLabel
    }

    @MainActor
    private func waitForValue(
        _ expectedValue: String,
        in element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.value as? String == expectedValue {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return element.value as? String == expectedValue
    }

    @MainActor
    private func waitForLabelToChange(
        from label: String,
        in element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists, element.label != label {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return element.exists && element.label != label
    }

    @MainActor
    private func waitForHittableInViewport(
        _ element: XCUIElement,
        app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists, element.isHittable {
                let frame = element.frame
                if !frame.isEmpty,
                   app.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                    return true
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        } while Date() < deadline
        guard element.exists, element.isHittable else { return false }
        let frame = element.frame
        return !frame.isEmpty
            && app.frame.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    @MainActor
    private func revealContextMenu(
        on anchor: XCUIElement,
        expecting expectedButtons: [String],
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            anchor.waitForExistence(timeout: 8),
            "The row anchor was unavailable before opening its context menu",
            file: file,
            line: line
        )

        let anchorLabel = anchor.label
        let pressOffsets: [CGFloat] = [0.50, 0.35, 0.65]
        for (attempt, horizontalOffset) in pressOffsets.enumerated() {
            if waitForAnyButton(expectedButtons, in: app, timeout: 0.2) {
                return
            }

            let rowButton = app.buttons
                .containing(NSPredicate(format: "label CONTAINS %@", anchorLabel))
                .firstMatch
            let pressTarget = rowButton.exists && rowButton.isHittable
                ? rowButton
                : anchor
            guard waitForHittableInViewport(
                pressTarget,
                app: app,
                timeout: 2
            ) else {
                continue
            }

            pressTarget
                .coordinate(
                    withNormalizedOffset: CGVector(
                        dx: horizontalOffset,
                        dy: 0.50
                    )
                )
                .press(forDuration: 1.25 + Double(attempt) * 0.20)

            if waitForAnyButton(expectedButtons, in: app, timeout: 4) {
                return
            }

            // A failed synthetic long press can occasionally be interpreted as
            // the row's normal tap. Return to the exact list and retry the
            // context gesture; the expected action assertion still has to pass.
            let closeEntry = app.buttons["entry-close-button"]
            if closeEntry.exists {
                closeEntry.tap()
                _ = anchor.waitForExistence(timeout: 6)
            }
        }

        XCTFail(
            "Context menu did not expose any expected action: \(expectedButtons.joined(separator: ", "))",
            file: file,
            line: line
        )
    }

    @MainActor
    private func waitForAnyButton(
        _ identifiers: [String],
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if identifiers.contains(where: { app.buttons[$0].exists }) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return identifiers.contains(where: { app.buttons[$0].exists })
    }

    @MainActor
    private func waitForDurableDraftRecoveryAdvance(
        after previousGeneration: UInt64,
        in element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let generations = draftRecoveryGenerations(in: element),
               generations.current > previousGeneration,
               generations.durable == generations.current {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        guard let generations = draftRecoveryGenerations(in: element) else { return false }
        return generations.current > previousGeneration
            && generations.durable == generations.current
    }

    @MainActor
    private func draftRecoveryGenerations(
        in element: XCUIElement
    ) -> (durable: UInt64, current: UInt64)? {
        let components = element.label.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2,
              let durable = UInt64(components[0]),
              let current = UInt64(components[1])
        else { return nil }
        return (durable, current)
    }

    @MainActor
    private func hasVisibleTopTrailingRemoveBadge(in screenshot: XCUIScreenshot) -> Bool {
        guard let image = screenshot.image.cgImage else { return false }
        let regionSide = max(min(image.width, image.height) / 3, 1)
        let region = CGRect(
            x: image.width - regionSide,
            y: 0,
            width: regionSide,
            height: regionSide
        )
        guard let cropped = image.cropping(to: region) else { return false }

        let width = cropped.width
        let height = cropped.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))

        var darkPixelCount = 0
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[offset])
            let green = Int(pixels[offset + 1])
            let blue = Int(pixels[offset + 2])
            let alpha = Int(pixels[offset + 3])
            if alpha > 200, red + green + blue < 210 {
                darkPixelCount += 1
            }
        }
        return Double(darkPixelCount) / Double(max(width * height, 1)) > 0.08
    }

    @MainActor
    private func averageTimelineHeaderLuminance(
        in screenshot: XCUIScreenshot
    ) -> Double? {
        guard let image = screenshot.image.cgImage else { return nil }
        // A forced 360-point production presentation offset exposes this
        // normalized band on every supported iPhone. The real Timeline header
        // is dark; the regressed NavigationStack host was nearly pure white.
        let region = CGRect(
            x: CGFloat(image.width) * 0.25,
            y: CGFloat(image.height) * 0.10,
            width: CGFloat(image.width) * 0.50,
            height: CGFloat(image.height) * 0.12
        ).integral
        guard let cropped = image.cropping(to: region) else { return nil }

        let width = cropped.width
        let height = cropped.height
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))

        var luminance = 0.0
        var sampleCount = 0
        for offset in stride(from: 0, to: pixels.count, by: 16) {
            let red = Double(pixels[offset]) / 255
            let green = Double(pixels[offset + 1]) / 255
            let blue = Double(pixels[offset + 2]) / 255
            let alpha = Double(pixels[offset + 3]) / 255
            guard alpha > 0.8 else { continue }
            luminance += 0.2126 * red + 0.7152 * green + 0.0722 * blue
            sampleCount += 1
        }
        guard sampleCount > 0 else { return nil }
        return luminance / Double(sampleCount)
    }

    @MainActor
    private func moveEntryToTrash(title: String, in app: XCUIApplication) {
        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        revealContextMenu(
            on: titleLabel,
            expecting: ["Move to Trash", "Move 1 Entry to Trash"],
            in: app
        )

        let moveButton = app.buttons["Move to Trash"].exists
            ? app.buttons["Move to Trash"]
            : app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Move")).element(boundBy: 0)
        XCTAssertTrue(moveButton.waitForExistence(timeout: 4))
        moveButton.tap()
        XCTAssertTrue(titleLabel.waitForNonExistence(timeout: 6))
    }

    @MainActor
    private func moveEntryToTrashBySwipe(
        title: String,
        in app: XCUIApplication
    ) {
        let titleLabel = app.staticTexts[title]
        XCTAssertTrue(titleLabel.waitForExistence(timeout: 8))
        titleLabel.swipeLeft()

        let trashButton = app.buttons["mobile-entry-swipe-trash"].exists
            ? app.buttons["mobile-entry-swipe-trash"]
            : app.buttons["Trash"]
        if trashButton.waitForExistence(timeout: 2) {
            trashButton.tap()
        }
        XCTAssertTrue(titleLabel.waitForNonExistence(timeout: 8))
    }

    @MainActor
    private func openTrash(in app: XCUIApplication) {
        openMobileMoreMenu(in: app)

        let trashButton = app.buttons["mobile-more-trash"].exists
            ? app.buttons["mobile-more-trash"]
            : app.buttons["Trash"]
        XCTAssertTrue(trashButton.waitForExistence(timeout: 6))
        trashButton.tap()

        XCTAssertTrue(app.staticTexts["Trash"].waitForExistence(timeout: 6))
    }

    @MainActor
    private func selectTrashRowsForExactAction(
        targetTitle: String,
        otherTitle: String,
        in app: XCUIApplication
    ) {
        let target = app.staticTexts[targetTitle]
        let other = app.staticTexts[otherTitle]
        XCTAssertTrue(target.waitForExistence(timeout: 8))
        XCTAssertTrue(other.waitForExistence(timeout: 8))

        revealContextMenu(on: target, expecting: ["Preview"], in: app)
        let preview = app.buttons["Preview"]
        XCTAssertTrue(preview.waitForExistence(timeout: 4))
        preview.tap()
        assertEditorTitle(targetTitle, in: app)
        app.buttons["entry-close-button"].tap()
        XCTAssertTrue(target.waitForExistence(timeout: 8))

        // The Trash header has its own "Select" button
        // (`mobile-trash-select`) that starts an empty selection, so "Select"
        // alone cannot prove the row menu is open or pick the row's item.
        // "Preview" exists only in the row menu, and context-menu items do
        // not carry custom identifiers, so exclude the header by identifier.
        revealContextMenu(on: target, expecting: ["Preview"], in: app)
        let select = app.buttons.matching(
            NSPredicate(
                format: "label == %@ AND identifier != %@",
                "Select",
                "mobile-trash-select"
            )
        ).firstMatch
        XCTAssertTrue(select.waitForExistence(timeout: 4))
        select.tap()
        let selectionCount = app.staticTexts["mobile-selection-count"]
        XCTAssertTrue(selectionCount.waitForExistence(timeout: 4))
        XCTAssertTrue(waitForLabel("1 selected", in: selectionCount, timeout: 4))

        other.tap()
        XCTAssertTrue(waitForLabel("2 selected", in: selectionCount, timeout: 4))
    }

    @MainActor
    private func openMobileMoreMenu(in app: XCUIApplication) {
        let moreButton = app.buttons["mobile-header-more-menu"]
        XCTAssertTrue(moreButton.waitForExistence(timeout: 8))
        moreButton.tap()
    }

    @MainActor
    private func waitForJournalSafety(
        _ level: String,
        identifier: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let button = app.buttons[identifier]
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if button.exists, String(describing: button.value ?? "") == level {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    @MainActor
    private func openJournalsManager(in app: XCUIApplication) {
        let switcher = app.buttons["journal-switcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 8))
        switcher.tap()
        let manage = app.buttons["Manage Journals…"].firstMatch
        XCTAssertTrue(manage.waitForExistence(timeout: 4))
        manage.tap()
        let newButton = app.buttons["journals-new-button"]
        XCTAssertTrue(newButton.waitForExistence(timeout: 6))
        XCTAssertTrue(
            waitForHittableInViewport(newButton, app: app, timeout: 4),
            "The journals sheet did not settle."
        )
    }

    @MainActor
    private func attachScreenshot(named name: String, in app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func selectJournal(_ name: String, in app: XCUIApplication) {
        let switcher = app.buttons["journal-switcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 8))
        switcher.tap()
        // The Journal tab shares its label with the default journal.
        let choice = app.buttons
            .matching(NSPredicate(format: "label == %@ AND NOT identifier BEGINSWITH %@", name, "mobile-tab-"))
            .firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 4), "Journal \(name) is not in the switcher.")
        choice.tap()
        // Let the menu finish closing before the next tap.
        _ = app.buttons["Manage Journals…"].waitForNonExistence(timeout: 4)
        XCTAssertTrue(
            waitForAccessibilityValue(name, of: switcher, timeout: 6),
            "Switcher did not move to \(name)."
        )
    }

    @MainActor
    private func waitForAccessibilityValue(
        _ expected: String,
        of element: XCUIElement,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists, String(describing: element.value ?? "") == expected {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    @MainActor
    private func openTodayFromMobileMoreMenu(in app: XCUIApplication) {
        openMobileMoreMenu(in: app)
        let openToday = app.buttons["mobile-more-open-today"]
        XCTAssertTrue(openToday.waitForExistence(timeout: 8))
        openToday.tap()
    }

    @MainActor
    private func waitForLabelChange(
        of element: XCUIElement,
        from original: String,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if element.exists, element.label != original {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }

    @MainActor
    private func selectMobileMoreItem(
        identifier: String,
        expectedHeader: String,
        in app: XCUIApplication
    ) {
        let header = app.staticTexts["mobile-header-title"]
        XCTAssertTrue(header.waitForExistence(timeout: 4))

        for _ in 0..<3 {
            let item = app.buttons[identifier]
            if !item.exists {
                openMobileMoreMenu(in: app)
            }
            XCTAssertTrue(item.waitForExistence(timeout: 4))
            item.tap()
            if waitForLabel(expectedHeader, in: header, timeout: 3) {
                return
            }
        }

        XCTAssertTrue(waitForLabel(expectedHeader, in: header, timeout: 1))
    }

    @MainActor
    private func editableBodyField(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(identifier: "entry-body-field")
            .firstMatch
    }

    @MainActor
    private func renderedBody(in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(identifier: "entry-body-markdown")
            .firstMatch
    }

    @MainActor
    private func focusEditableBodyField(
        in app: XCUIApplication,
        timeout: TimeInterval = 4
    ) -> XCUIElement {
        var bodyField = editableBodyField(in: app)
        if bodyField.exists {
            bodyField.tap()
            return bodyField
        }

        let rendered = renderedBody(in: app)
        XCTAssertTrue(rendered.waitForExistence(timeout: timeout))
        rendered.tap()

        bodyField = editableBodyField(in: app)
        XCTAssertTrue(bodyField.waitForExistence(timeout: timeout))
        bodyField.tap()
        return bodyField
    }

    @MainActor
    private func entryBodyContains(_ text: String, in app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let predicate = NSPredicate(format: "label CONTAINS %@", text)
        var activatedRenderedBody = false
        repeat {
            let bodyField = editableBodyField(in: app)
            if bodyField.exists, String(describing: bodyField.value ?? "").contains(text) {
                return true
            }
            if app.staticTexts.containing(predicate).firstMatch.exists {
                return true
            }
            let rendered = renderedBody(in: app)
            if rendered.exists {
                if rendered.label.contains(text)
                    || String(describing: rendered.value ?? "").contains(text) {
                    return true
                }
                if !activatedRenderedBody {
                    rendered.tap()
                    activatedRenderedBody = true
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return false
    }

    @MainActor
    private func editorBodyContains(
        _ text: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var activatedRenderedBody = false
        repeat {
            let bodyField = editableBodyField(in: app)
            if bodyField.exists,
               String(describing: bodyField.value ?? "").contains(text) {
                return true
            }
            let rendered = renderedBody(in: app)
            if rendered.exists {
                if rendered.label.contains(text)
                    || String(describing: rendered.value ?? "").contains(text) {
                    return true
                }
                if !activatedRenderedBody {
                    rendered.tap()
                    activatedRenderedBody = true
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return false
    }
}

private extension XCUIElement {
    func waitForLabelContaining(_ text: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if exists, label.contains(text) {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        return false
    }
}
