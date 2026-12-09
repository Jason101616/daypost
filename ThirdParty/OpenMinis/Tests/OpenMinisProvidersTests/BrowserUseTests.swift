import XCTest
import WebKit
@testable import OpenMinisProviders

@MainActor
final class BrowserUseTests: XCTestCase {
    private func browserWithPage(_ html: String) async throws -> (AssistantBrowser, AssistantBrowserTab) {
        let browser = AssistantBrowser(dataStore: .nonPersistent())
        let tab = browser.newTab()
        tab.webView.loadHTMLString(html, baseURL: URL(string: "https://daypost.test/page")!)
        for _ in 0..<100 where tab.webView.isLoading || tab.webView.url == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        return (browser, tab)
    }

    private func run(_ browser: AssistantBrowser, _ args: [String: Any]) async throws -> AssistantToolOutput {
        try await BrowserUseTool(browser: browser).run(AssistantArguments(args))
    }

    func testActionsParseAndOnlyActingActionsAsk() async throws {
        let tool = BrowserUseTool(browser: AssistantBrowser(dataStore: .nonPersistent()))
        XCTAssertEqual(tool.spec.scope, .web)
        XCTAssertEqual(tool.spec.effect, .outside)
        for action in ["click", "type", "execute_js", "set_cookies"] {
            let asks = await tool.needsConfirmation(AssistantArguments(["action": action]))
            XCTAssertTrue(asks, action)
        }
        for action in ["navigate", "screenshot", "get_text", "get_readable", "scroll", "list_tabs", "get_cookies"] {
            let asks = await tool.needsConfirmation(AssistantArguments(["action": action]))
            XCTAssertFalse(asks, action)
        }
        let silent = await BrowserUseTool(browser: AssistantBrowser(dataStore: .nonPersistent()), asks: { false })
            .needsConfirmation(AssistantArguments(["action": "click"]))
        XCTAssertFalse(silent)

        let preview = await tool.preview(AssistantArguments(["action": "type", "selector": "#q", "text": "hello"]))
        XCTAssertEqual(preview?.verb, "Type on the page")
        XCTAssertEqual(preview?.body, "hello")
        let bad = try await tool.run(AssistantArguments(["action": "teleport"]))
        XCTAssertTrue(bad.isError)
        XCTAssertEqual(UserAgentProfile.parse(" Desktop "), .desktopSafari)
        XCTAssertNil(UserAgentProfile.parse("netscape"))
    }

    func testNavigateRefusesOtherSchemesAndTabsAreCapped() async throws {
        let browser = AssistantBrowser(dataStore: .nonPersistent())
        let file = try await run(browser, ["action": "navigate", "url": "file:///etc/hosts"])
        XCTAssertTrue(file.isError)
        XCTAssertTrue(file.text.contains("Only http:// and https://"))
        for _ in 0..<(AssistantBrowser.maxTabs - 1) { _ = try await run(browser, ["action": "new_tab"]) }
        let over = try await run(browser, ["action": "new_tab"])
        XCTAssertTrue(over.isError)
        let list = try await run(browser, ["action": "list_tabs"])
        XCTAssertEqual(list.text.components(separatedBy: "about:blank").count - 1, AssistantBrowser.maxTabs)
        let closed = try await run(browser, ["action": "close_tab", "tab_id": 1])
        XCTAssertTrue(closed.text.hasPrefix("Closed tab 1."))
        let gone = try await run(browser, ["action": "get_text", "tab_id": 1])
        XCTAssertTrue(gone.isError)
    }

    func testReadClickTypeAndScriptOnALocalPage() async throws {
        let (browser, _) = try await browserWithPage("""
        <html><head><title>Trip notes</title></head><body>
        <h1>Lisbon</h1><p>Tram 28 at nine.</p>
        <input id="q" value=""><button id="go" onclick="document.getElementById('out').textContent='went:'+document.getElementById('q').value">Go</button>
        <div id="out"></div>
        <script>function ask(){ return confirm('Leave?'); }</script>
        </body></html>
        """)
        let text = try await run(browser, ["action": "get_text"])
        XCTAssertFalse(text.isError, text.text)
        XCTAssertTrue(text.text.contains("Tram 28 at nine."), text.text)

        let typed = try await run(browser, ["action": "type", "selector": "#q", "text": "Belém"])
        XCTAssertFalse(typed.isError, typed.text)
        XCTAssertTrue(typed.text.contains("Typed"), typed.text)
        let clicked = try await run(browser, ["action": "click", "selector": "#go"])
        XCTAssertFalse(clicked.isError, clicked.text)
        XCTAssertTrue(clicked.text.contains("Clicked <BUTTON>"), clicked.text)
        XCTAssertTrue(clicked.text.contains("DOM:"), "click is followed by the change summary")

        let script = try await run(browser, ["action": "execute_js", "script": "return {out: document.getElementById('out').textContent, rect: document.body.getBoundingClientRect().width > 0, answer: ask()}"])
        XCTAssertFalse(script.isError, script.text)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(script.text.components(separatedBy: "\n")[0].utf8)) as? [String: Any])
        XCTAssertEqual(json["out"] as? String, "went:Belém")
        XCTAssertEqual(json["rect"] as? Bool, true)
        XCTAssertEqual(json["answer"] as? Bool, false, "confirm() is answered Cancel")
        XCTAssertTrue(script.text.contains("confirm(\"Leave?\") → Cancel"), "the dialog is reported")

        let thrown = try await run(browser, ["action": "execute_js", "script": "throw new Error('nope')"])
        XCTAssertTrue(thrown.isError)
        XCTAssertTrue(thrown.text.contains("nope"), thrown.text)
    }

    func testCookiesAreListedWithoutValues() async throws {
        let (browser, tab) = try await browserWithPage("<html><body>hi</body></html>")
        let set = try await run(browser, ["action": "set_cookies", "cookies": #"[{"name":"session","value":"s3cr3t","http_only":true}]"#])
        XCTAssertFalse(set.isError, set.text)
        let cookies = await tab.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertEqual(cookies.first { $0.name == "session" }?.value, "s3cr3t")
        let listed = try await run(browser, ["action": "get_cookies"])
        XCTAssertTrue(listed.text.contains("session — domain daypost.test"), listed.text)
        XCTAssertTrue(listed.text.contains("HttpOnly"))
        XCTAssertFalse(listed.text.contains("s3cr3t"), "values never reach the model")
    }

    func testFormattersAsUpstream() {
        XCTAssertEqual(AssistantBrowserTab.domSummary(["mutations": 0]), "DOM: no changes detected")
        XCTAssertEqual(
            AssistantBrowserTab.domSummary(["mutations": 3, "addedTags": ["LI": 2], "attrChanges": 1, "titleNow": "List"]),
            "DOM: 3 mutations — added: 2 LI; 1 attr updates; title: List"
        )
        XCTAssertEqual(BrowserUseFormat.formatJSONResult(["typed": true, "selector": "#q", "length": 5]), "Typed 5 chars into #q")
        XCTAssertEqual(BrowserUseFormat.stringifyJSReturn(["n": Double.nan]), #"{"n":null}"#)
        var deep: Any = "leaf"
        for _ in 0..<80 { deep = [deep] }
        XCTAssertTrue(BrowserUseFormat.stringifyJSReturn(deep).contains("truncated: nesting deeper than 64"))
    }
}
