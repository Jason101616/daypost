import XCTest

/// Me › Assistant › Soul and › Memory: name the Assistant, save a global
/// memory, and see both come back. No AI provider is called.
/// Set `LOCALJOURNAL_SHOT_DIR` to also save a PNG of each state there.
final class AssistantSoulMemorySettingsTests: XCTestCase {
    private var shotDirectory: URL? {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_SHOT_DIR"].map { URL(fileURLWithPath: $0) }
    }

    @MainActor
    func testNameTheAssistantAndSaveAGlobalMemory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        // Soul and Memory live in Application Support, not the per-test root:
        // use values unique to this run.
        let name = "Pip\(UUID().uuidString.prefix(4))"
        let soul = app.buttons["assistant-soul"]
        for _ in 0..<6 where !soul.isHittable { app.swipeUp() }
        XCTAssertTrue(soul.waitForExistence(timeout: 10))
        shot("01-assistant-settings")
        soul.tap()

        let field = app.textFields["soul-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(name)
        let personality = app.textViews["soul-personality"]
        personality.tap()
        personality.typeText(" Curious.")
        app.buttons["soul-save"].tap()
        XCTAssertTrue(app.staticTexts["soul-saved"].waitForExistence(timeout: 5))
        shot("02-soul-saved")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch.waitForExistence(timeout: 5),
                      "the Soul row shows the new name")

        let memory = app.buttons["assistant-memory"]
        for _ in 0..<6 where !memory.isHittable { app.swipeUp() }
        memory.tap()
        let global = app.textViews["memory-global"]
        XCTAssertTrue(global.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["memory-asks"].exists)
        let note = "Lives near \(name)"
        global.tap()
        global.typeText("\n" + note)
        // The editor grows as it is typed in; the form is lazy, so bring Save back.
        let save = app.buttons["memory-global-save"]
        for _ in 0..<6 where !save.isHittable { app.swipeUp() }
        save.tap()
        XCTAssertTrue(app.buttons["Saved"].waitForExistence(timeout: 5))
        shot("03-memory-saved")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        memory.tap()
        XCTAssertTrue((app.textViews["memory-global"].value as? String ?? "").contains(note), "global memory persists")
        shot("04-memory-reopened")
    }

    @MainActor
    func testHelperModelIsKept() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        func openSettings() {
            let assistant = app.buttons["settings-assistant"]
            for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
            assistant.tap()
        }
        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        openSettings()

        let field = app.textFields["assistant-helper-model"]
        for _ in 0..<6 where !field.isHittable { app.swipeUp() }
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        if let current = field.value as? String, !current.isEmpty, current != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        let model = "helper-\(UUID().uuidString.prefix(4).lowercased())"
        field.typeText(model + "\n")
        shot("05-helper-model")
        app.buttons["Done"].firstMatch.tap()

        openSettings()
        let again = app.textFields["assistant-helper-model"]
        for _ in 0..<6 where !again.isHittable { app.swipeUp() }
        XCTAssertEqual(again.value as? String, model)
        again.tap()
        again.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: model.count) + "\n")
    }

    @MainActor
    func testAddASkillByPasting() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-skills"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        // Skills added by earlier runs stay on the simulator and sort first.
        let creator = app.switches["skill-toggle-skill-creator"]
        for _ in 0..<10 where !creator.exists { app.swipeUp() }
        XCTAssertTrue(creator.waitForExistence(timeout: 5), "the bundled skill-creator is there")

        let tag = UUID().uuidString.prefix(4).lowercased()
        let add = app.buttons["skill-add"]
        for _ in 0..<10 where !add.isHittable { app.swipeUp() }
        add.tap()
        let mode = app.segmentedControls["skill-import-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.buttons["Paste"].tap()
        let text = app.textViews["skill-import-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap()
        text.typeText("---\nname: Packing \(tag)\ndescription: Builds a packing list\n---\nList what to pack.\n")
        shot("07-skill-paste")
        app.buttons["skill-import-add"].tap()

        let toggle = app.switches["skill-toggle-packing-\(tag)"]
        // Earlier runs leave many skills behind; the list is lazy, so look both ways.
        XCTAssertTrue(app.textViews["skill-import-text"].waitForNonExistence(timeout: 5), "the import sheet closes")
        if !toggle.waitForExistence(timeout: 2) {
            for _ in 0..<15 where !toggle.exists { app.swipeDown() }
            for _ in 0..<30 where !toggle.exists { app.swipeUp() }
        }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.value as? String, "1")
        shot("08-skills-list")
    }

    @MainActor
    func testBackupScreenChecksThePassphrase() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-backup"]
        for _ in 0..<15 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()

        XCTAssertTrue(app.switches["assistant-backup-memory"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["assistant-backup-chats"].value as? String, "1")
        let now = app.buttons["assistant-backup-now"]
        XCTAssertTrue(now.isEnabled)

        let encrypt = app.switches["assistant-backup-encrypt"]
        encrypt.switches.firstMatch.exists ? encrypt.switches.firstMatch.tap() : encrypt.tap()
        let field = app.secureTextFields["assistant-backup-passphrase"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("short")
        XCTAssertFalse(now.isEnabled, "a short passphrase is refused")
        XCTAssertTrue(app.staticTexts["Use at least 8 characters."].exists)
        shot("09-backup")
        XCTAssertTrue(app.buttons["assistant-restore"].exists)
    }

    @MainActor
    func testAssistantSettingsSpeakChinese() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { _ = loading.waitForNonExistence(timeout: 90) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let skills = app.buttons["assistant-skills"]
        for _ in 0..<6 where !skills.isHittable { app.swipeUp() }
        XCTAssertTrue(skills.waitForExistence(timeout: 10))
        XCTAssertTrue(skills.label.contains("技能"), "upstream's Chinese for Skills, got \(skills.label)")
        shot("10-assistant-zh")
    }

    @MainActor
    func testASettingsLinkOpensItsPage() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }
        XCTAssertTrue(app.buttons["mobile-tab-me"].waitForExistence(timeout: 15))

        app.open(URL(string: "daypost://assistant/settings/backup")!)
        XCTAssertTrue(app.switches["assistant-backup-memory"].waitForExistence(timeout: 10), "the link opens Backup & Restore")
        shot("11-link-backup")
        app.buttons["assistant-link-done"].tap()
        XCTAssertTrue(app.switches["assistant-backup-memory"].waitForNonExistence(timeout: 5))

        app.open(URL(string: "daypost://assistant/settings/storage")!)
        let total = app.descendants(matching: .any)["assistant-storage-total"]
        XCTAssertTrue(total.waitForExistence(timeout: 10), "upstream's settings/storage, with the sizes counted")
        shot("12-storage")
        app.buttons["assistant-link-done"].tap()
    }

    @MainActor
    func testAddASubAgent() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-subagents-settings"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.buttons["subagent-General Sub Agent"].waitForExistence(timeout: 5), "the built-in is always there")

        let name = "Trips\(UUID().uuidString.prefix(4))"
        let add = app.buttons["subagent-add"]
        guard add.waitForExistence(timeout: 3) else { return }  // roster full from earlier runs
        add.tap()
        let field = app.textFields["subagent-name"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(name)
        let description = app.textFields["subagent-description"]
        description.tap()
        description.typeText("Compares past trips")
        shot("06-subagent-editor")
        app.buttons["subagent-save"].tap()

        let row = app.buttons["subagent-\(name)"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        shot("07-subagents")
        row.swipeLeft()
        app.buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testBrowserSettingsKeepTheAskSwitch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-browser-settings"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        let asks = app.switches["browser-asks"]
        XCTAssertTrue(asks.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["browser-enabled"].exists)
        XCTAssertTrue(app.buttons["browser-clear"].exists)
        let before = asks.value as? String
        asks.switches.firstMatch.exists ? asks.switches.firstMatch.tap() : asks.tap()
        let after = asks.value as? String
        XCTAssertNotEqual(before, after)
        shot("09-browser-settings")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(asks.waitForExistence(timeout: 5))
        XCTAssertEqual(asks.value as? String, after, "the switch is kept")
        // Leave it as found for the next run.
        asks.switches.firstMatch.exists ? asks.switches.firstMatch.tap() : asks.tap()
    }

    @MainActor
    func testFilesScreenOpens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-files"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.switches["files-ask"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches["files-ask"].value as? String, "0", "saving files does not ask by default")
        XCTAssertTrue(app.navigationBars["Files"].exists)
        shot("10-files")
    }

    @MainActor
    func testChatsScreenMakesAFolder() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-chats"]
        for _ in 0..<8 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()

        let newFolder = app.buttons["chats-new-folder"]
        XCTAssertTrue(newFolder.waitForExistence(timeout: 10))
        newFolder.tap()
        let name = "Trips \(Int.random(in: 1000...9999))"
        let field = app.alerts.textFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.typeText(name)
        app.alerts.buttons["Create"].tap()
        XCTAssertTrue(app.buttons["folder-menu-\(name)"].waitForExistence(timeout: 5), "the new folder is listed")
        shot("chats-folder")

        app.buttons["folder-menu-\(name)"].tap()
        let remove = app.buttons["Remove Folder"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(app.buttons["folder-menu-\(name)"].waitForNonExistence(timeout: 5), "removing the folder keeps no trace")
    }

    @MainActor
    func testScheduledTasksScreenOpens() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-scheduled"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.staticTexts["scheduled-empty"].waitForExistence(timeout: 10), "no tasks until the Assistant schedules one")
        shot("scheduled-empty")
    }

    @MainActor
    func testThinkingScreenShowsWhatAModelIsSent() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-thinking"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        link.tap()
        XCTAssertTrue(app.buttons["thinking-add-rule"].waitForExistence(timeout: 10))
        let sends = app.staticTexts["thinking-sends"]
        for _ in 0..<4 where !sends.isHittable { app.swipeUp() }
        XCTAssertTrue(sends.waitForExistence(timeout: 10))
        XCTAssertTrue(sends.label.hasPrefix("Sends:"))
        shot("thinking-settings")
    }

    @MainActor
    func testBalanceScreenOpensWithoutAProvider() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-JournalBrowseMode", "timeline"]
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_SUFFIX"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ROOT_OWNERSHIP_TOKEN"] = UUID().uuidString
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_ACTIVATE_V3_WRITER"] = "1"
        app.launchEnvironment["LOCALJOURNAL_UI_TEST_DISABLE_PHOTOKIT"] = "1"
        app.launch()
        let loading = app.staticTexts["Daypost loading"].firstMatch
        if loading.waitForExistence(timeout: 2) { XCTAssertTrue(loading.waitForNonExistence(timeout: 90)) }

        let me = app.buttons["mobile-tab-me"]
        XCTAssertTrue(me.waitForExistence(timeout: 15))
        me.tap()
        let assistant = app.buttons["settings-assistant"]
        for _ in 0..<10 where !assistant.isHittable { app.swipeUp() }
        assistant.tap()

        let link = app.buttons["assistant-quota"]
        for _ in 0..<6 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.waitForExistence(timeout: 10))
        // Upstream's Keep Screen Awake and Screen Saver sit right below.
        let keepAwake = app.switches["assistant-keep-awake"]
        for _ in 0..<3 where !keepAwake.isHittable { app.swipeUp() }
        XCTAssertTrue(keepAwake.exists)
        XCTAssertEqual(keepAwake.value as? String, "0", "off by default")
        let screenSaver = app.buttons["assistant-screen-saver"]
        for _ in 0..<3 where !screenSaver.isHittable && !app.otherElements["assistant-screen-saver"].isHittable { app.swipeUp() }
        XCTAssertTrue(screenSaver.exists || app.otherElements["assistant-screen-saver"].exists)
        // Upstream's Live Activity for chats at work: on until turned off.
        let liveActivity = app.switches["assistant-live-activity"]
        for _ in 0..<3 where !liveActivity.isHittable { app.swipeUp() }
        XCTAssertEqual(liveActivity.value as? String, "1", "on by default")
        let lock = app.buttons["assistant-lock"]
        // Above Keep Screen On.
        for _ in 0..<3 where !lock.isHittable { app.swipeDown() }
        XCTAssertTrue(lock.exists, "Face ID lock settings")
        // Upstream's voice settings: reading aloud is off until turned on.
        let voice = app.buttons["assistant-voice"]
        // Above Keep Screen On.
        for _ in 0..<3 where !voice.isHittable { app.swipeDown() }
        XCTAssertTrue(voice.exists, "Voice settings")
        voice.tap()
        let readReplies = app.switches["assistant-read-replies"]
        XCTAssertTrue(readReplies.waitForExistence(timeout: 10))
        XCTAssertEqual(readReplies.value as? String, "0", "off by default")
        XCTAssertTrue(app.buttons["assistant-dictation-language"].exists || app.otherElements["assistant-dictation-language"].exists)
        let correction = app.switches["assistant-voice-correction"]
        XCTAssertTrue(correction.exists, "upstream's voice correction")
        XCTAssertEqual(correction.value as? String, "0", "off until turned on")
        // Upstream's voice services: the system voice until one is chosen.
        let service = app.buttons["assistant-voice-service"]
        XCTAssertTrue(service.exists || app.otherElements["assistant-voice-service"].exists)
        XCTAssertFalse(app.staticTexts["assistant-voice-key-status"].exists, "no key row for the system voice")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        // Wait for the pop to finish before scrolling back to the link.
        XCTAssertTrue(app.switches["assistant-keep-awake"].waitForExistence(timeout: 10) || link.waitForExistence(timeout: 5))
        // isHittable is true even under the translucent navigation bar; scroll it clear.
        let barBottom = app.navigationBars.firstMatch.frame.maxY
        for _ in 0..<6 where !link.isHittable || link.frame.minY < barBottom + 8 { app.swipeDown() }
        link.tap()
        XCTAssertTrue(app.navigationBars["Balance & Quota"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["quota-refresh"].exists)
        shot("quota-settings")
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
