import XCTest

/// Walks the AI setup from "Draft with AI" to Connected and Settings, with
/// the provider answered by the app's scripted check (no account, no network).
/// Set `LOCALJOURNAL_SHOT_DIR` to also save a PNG of each state there.
final class DiaryAISetupFlowTests: XCTestCase {
    private var shotDirectory: URL? {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_SHOT_DIR"].map { URL(fileURLWithPath: $0) }
    }

    @MainActor
    func testSetupFlowShowsEachStateAndEndsConnected() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launchEnvironment["LOCALJOURNAL_AI_STUB"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        // Always visible, even before any setup.
        app.buttons["Today"].firstMatch.tap()
        let draft = app.buttons["today-draft"]
        XCTAssertTrue(draft.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["today-connect-ai"].exists)
        shot("01-entry-point-today")
        draft.tap()

        // The data notice comes first, once.
        let agree = app.buttons["ai-setup-agree"]
        XCTAssertTrue(agree.waitForExistence(timeout: 20), "setup opens in place of a dead end")
        shot("01b-data-notice")
        agree.tap()

        let anthropic = app.buttons["ai-setup-provider-anthropic"]
        XCTAssertTrue(anthropic.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["ai-setup-provider-openRouter"].exists)
        shot("02-provider")
        anthropic.tap()

        let key = app.secureTextFields["ai-setup-key"]
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["ai-setup-continue"].isEnabled, "Continue waits for a key")
        shot("03-empty")

        // Leaving typed input asks first.
        type("slow-key", into: key)
        app.buttons["ai-setup-continue"].tap()
        XCTAssertTrue(app.staticTexts["Checking key…"].waitForExistence(timeout: 5))
        shot("04-checking")
        app.buttons["ai-setup-back"].tap()
        let discard = app.buttons["Discard"].firstMatch
        XCTAssertTrue(discard.waitForExistence(timeout: 5))
        discard.tap()
        XCTAssertTrue(anthropic.waitForExistence(timeout: 5))
        anthropic.tap()

        // An invalid key: its cause, a fix, and no way to continue anyway.
        type("invalid-key", into: key)
        app.buttons["ai-setup-continue"].tap()
        let error = app.staticTexts["ai-setup-error"]
        XCTAssertTrue(error.waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("didn't accept this key"))
        XCTAssertTrue(app.buttons["ai-setup-open-console"].exists)
        XCTAssertFalse(app.buttons["ai-setup-anyway"].exists)
        shot("05-invalid-key")

        // Offline: try again, or continue anyway.
        type("offline-key", into: key, replacing: "invalid-key")
        app.buttons["ai-setup-continue"].tap()
        XCTAssertTrue(app.buttons["ai-setup-anyway"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["ai-setup-retry"].exists)
        shot("06-offline-continue-anyway")

        // Out of credit.
        type("quota-key", into: key, replacing: "offline-key")
        app.buttons["ai-setup-continue"].tap()
        XCTAssertTrue(app.buttons["ai-setup-anyway"].waitForExistence(timeout: 10))
        XCTAssertTrue(error.label.contains("out of credit"))
        shot("07-quota-continue-anyway")

        // A key that works: models, with the default chosen.
        type("sk-ant-works", into: key, replacing: "quota-key")
        app.buttons["ai-setup-continue"].tap()
        let sonnet = app.buttons["ai-setup-model-claude-sonnet-5-5"]
        if !sonnet.waitForExistence(timeout: 10) { shot("08-debug-models-missing") }
        XCTAssertTrue(sonnet.exists)
        XCTAssertTrue(app.buttons["ai-setup-done"].isEnabled, "the default is already chosen")
        shot("08-models")
        app.buttons["ai-setup-test-claude-sonnet-5-5"].tap()
        XCTAssertTrue(app.staticTexts["ai-test-reply"].waitForExistence(timeout: 10))
        shot("08b-quick-test")
        app.buttons["ai-test-close"].tap()
        let search = app.textFields["ai-setup-search"]
        search.tap()
        search.typeText("haiku")
        XCTAssertTrue(app.buttons["ai-setup-model-claude-haiku-5-5"].exists)
        XCTAssertFalse(sonnet.exists)
        shot("09-models-search")
        app.buttons["ai-setup-model-claude-haiku-5-5"].tap()
        app.buttons["ai-setup-done"].tap()

        XCTAssertTrue(app.staticTexts["ai-setup-connected"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["ai-setup-draft"].exists)
        shot("10-connected")
        app.buttons["ai-setup-not-now"].tap()

        // Today's checklist now points at the last step.
        if app.buttons["ai-draft-close"].waitForExistence(timeout: 2) { app.buttons["ai-draft-close"].tap() }
        if app.buttons["entry-close-button"].waitForExistence(timeout: 5) { app.buttons["entry-close-button"].tap() }
        let third = app.buttons["ai-checklist-step-3"]
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        shot("10b-today-checklist")

        // An empty day has nothing to draft from, so give it a title.
        app.buttons["today-write"].tap()
        let title = app.textFields["entry-title-field"]
        XCTAssertTrue(title.waitForExistence(timeout: 15))
        title.tap()
        title.typeText("Market walk")
        app.buttons["entry-close-button"].tap()

        // The first draft shows what will be sent before sending it.
        XCTAssertTrue(app.buttons["today-draft"].waitForExistence(timeout: 10))
        app.buttons["today-draft"].tap()
        let send = app.buttons["ai-draft-agree"]
        if !send.waitForExistence(timeout: 20) { shot("10c-debug-no-preview") }
        XCTAssertTrue(send.exists)
        shot("10c-what-is-sent")
        send.tap()
        XCTAssertTrue(app.staticTexts["ai-draft-text"].waitForExistence(timeout: 15))
        shot("10d-draft")
        app.buttons["ai-draft-close"].tap()
        if app.buttons["entry-close-button"].waitForExistence(timeout: 5) { app.buttons["entry-close-button"].tap() }
        XCTAssertTrue(app.buttons["today-draft"].waitForExistence(timeout: 10))
        XCTAssertFalse(third.exists, "all three done, so the checklist leaves")

        // Settings shows one summary row that opens the details.
        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 10))
        me.tap()
        let summary = app.buttons["settings-ai-summary"]
        for _ in 0..<8 where !summary.isHittable { app.swipeUp() }
        XCTAssertTrue(summary.waitForExistence(timeout: 5))
        XCTAssertTrue(summary.label.contains("Anthropic · claude-haiku-5-5"))
        shot("11-settings-summary")
        summary.tap()
        // The providers list, default first, then that provider's page.
        let row = app.buttons["ai-provider-anthropic"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["ai-default-badge"].exists || app.otherElements["ai-default-badge"].exists || row.label.contains("Default"))
        shot("11b-providers")
        // Models: every provider's models with search, the default marked.
        let models = app.buttons["ai-providers-models"]
        XCTAssertTrue(models.waitForExistence(timeout: 5))
        models.tap()
        XCTAssertTrue(app.buttons["ai-models-pick-anthropic-claude-haiku-5-5"].waitForExistence(timeout: 5))
        let modelSearch = app.searchFields.firstMatch
        if modelSearch.waitForExistence(timeout: 3) {
            modelSearch.tap()
            modelSearch.typeText("opus")
            XCTAssertTrue(app.buttons["ai-models-pick-anthropic-claude-opus-5-5"].waitForExistence(timeout: 5))
            XCTAssertFalse(app.buttons["ai-models-pick-anthropic-claude-haiku-5-5"].exists)
            shot("11c-models-search")
            for name in ["close", "Close", "Cancel"] where app.buttons[name].exists {
                app.buttons[name].tap()
                break
            }
        }
        let back = ["BackButton", "AI Providers", "Back"].map { app.buttons[$0] }.first { $0.waitForExistence(timeout: 2) }
        XCTAssertNotNil(back, "the Models page goes back to the providers: " + app.buttons.allElementsBoundByIndex.suffix(25).map { "\($0.identifier)|\($0.label)" }.joined(separator: ", "))
        back?.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(app.buttons["ai-manage-check"].waitForExistence(timeout: 5))
        app.buttons["ai-manage-check"].tap()
        XCTAssertTrue(app.staticTexts["ai-manage-status"].waitForExistence(timeout: 10))
        shot("12-manage")
        let remove1 = app.buttons["ai-manage-remove"]
        for _ in 0..<6 where !remove1.isHittable { app.swipeUp() }
        remove1.tap()
        let remove = app.buttons["Remove"].firstMatch
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(app.buttons["settings-ai-setup"].waitForExistence(timeout: 5))
    }

    /// Typing replaces whatever the field held.
    @MainActor
    private func type(_ text: String, into field: XCUIElement, replacing old: String? = nil) {
        field.tap()
        if let old {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: old.count))
        }
        field.typeText(text)
    }

    @MainActor
    private func shot(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let shotDirectory {
            try? FileManager.default.createDirectory(at: shotDirectory, withIntermediateDirectories: true)
            try? screenshot.pngRepresentation.write(to: shotDirectory.appendingPathComponent("\(name).png"))
        }
    }
}
