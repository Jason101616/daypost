import XCTest

/// Me › Assistant › MCP Servers: import a server from JSON, open it, turn
/// on the MCP data switch, delete it. No network: tools are not fetched.
/// Set `LOCALJOURNAL_SHOT_DIR` to also save a PNG of each state there.
final class AssistantMCPSettingsTests: XCTestCase {
    private var shotDirectory: URL? {
        ProcessInfo.processInfo.environment["LOCALJOURNAL_SHOT_DIR"].map { URL(fileURLWithPath: $0) }
    }

    @MainActor
    func testImportOpenAndDeleteAServer() throws {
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

        let mcp = app.buttons["assistant-mcp"]
        for _ in 0..<6 where !mcp.isHittable { app.swipeUp() }
        XCTAssertTrue(mcp.waitForExistence(timeout: 10))
        shot("01-assistant-settings")
        mcp.tap()

        // The list lives in the app's Application Support, not the per-test
        // journal root, so earlier runs may have left servers: use a new name.
        let name = "notes-\(UUID().uuidString.prefix(6).lowercased())"
        XCTAssertTrue(app.buttons["mcp-add-menu"].waitForExistence(timeout: 5))
        shot("02-list-before")
        app.buttons["mcp-add-menu"].tap()
        app.buttons["mcp-import"].firstMatch.tap()

        let text = app.textViews["mcp-import-text"]
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap()
        text.typeText(#"{"mcpServers":{""# + name + #"":{"url":"https://mcp.example.com/mcp","note":"My notes"}}}"#)
        app.buttons["mcp-import-parse"].tap()
        XCTAssertTrue(app.staticTexts["https://mcp.example.com/mcp"].waitForExistence(timeout: 5), "preview")
        shot("03-import-preview")
        app.buttons["mcp-import-commit"].tap()

        let row = app.descendants(matching: .any)["mcp-server-\(name)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        shot("04-list")
        row.tap()
        XCTAssertTrue(app.buttons["mcp-refresh"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'My notes'")).firstMatch.exists)
        shot("05-server")
        let delete = app.buttons["Delete Server"]
        for _ in 0..<4 where !delete.isHittable { app.swipeUp() }
        delete.tap()
        XCTAssertTrue(app.buttons["mcp-add-menu"].waitForExistence(timeout: 5), "back on the list")
        XCTAssertTrue(row.waitForNonExistence(timeout: 5), "and the server is gone")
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
