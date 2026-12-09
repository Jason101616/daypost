// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/BrowserUse/BrowserUseManager.swift` and `BrowserTabPool.swift`: the
// agent's own browser, a few WKWebView tabs the agent drives. Kept from
// upstream: navigate with its 30 s bound and timeout report, viewport and
// full-page screenshots, click / type / get_text / get_readable / scroll /
// scroll_and_collect / hover / find_elements / get_backbone / get_page_info,
// execute_js with the 45 s bound and in-page normalizer, wait_for_dom_stable,
// the post-action DOM change summary and URL-change notice, per-tab user
// agents and viewports, new / close / list tabs, JS dialogs answered with a
// default and reported to the agent, window.open in the same tab.
// Adapted for Daypost: no minis:// files, downloads, cookie backup, print
// bridge or history; get_cookies reports names and flags but never values
// (there is no shell to hand them to); fetch returns the response text.
import Foundation
import Observation
import WebKit
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One tab of the agent's browser.
@MainActor
@Observable
public final class AssistantBrowserTab: NSObject, Identifiable {
    public let id: Int
    public private(set) var url: String = ""
    public private(set) var title: String = ""
    public private(set) var isLoading = false
    public private(set) var profile: UserAgentProfile
    @ObservationIgnored public let webView: WKWebView
    @ObservationIgnored var viewport: (width: Int, height: Int)
    @ObservationIgnored private var navigation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private(set) var dialogs: [String] = []

    nonisolated static let navigationTimeout: TimeInterval = 30
    nonisolated static let executeJSTimeout: TimeInterval = 45
    nonisolated static let readActionTimeout: TimeInterval = 10
    nonisolated static let fullPageMaxHeight: CGFloat = 32_768

    init(id: Int, profile: UserAgentProfile, dataStore: WKWebsiteDataStore) {
        self.id = id
        self.profile = profile
        viewport = profile.viewportSize
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        if profile == .desktopSafari {
            configuration.userContentController.addUserScript(Self.desktopViewportScript(width: viewport.width))
        }
        #if os(iOS)
        configuration.defaultWebpagePreferences.preferredContentMode = profile == .desktopSafari ? .desktop : .mobile
        #endif
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: viewport.width, height: viewport.height), configuration: configuration)
        webView.customUserAgent = profile.userAgentString
        webView.allowsBackForwardNavigationGestures = true
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
    }

    /// Upstream's desktop viewport override, injected at document start.
    static func desktopViewportScript(width: Int) -> WKUserScript {
        let js = """
        (function() {
            var w = \(width);
            function apply() {
                var metas = document.querySelectorAll('meta[name="viewport"]');
                metas.forEach(function(m) { m.parentNode.removeChild(m); });
                var m = document.createElement('meta');
                m.name = 'viewport';
                m.content = 'width=' + w + ', initial-scale=1.0, user-scalable=yes';
                (document.head || document.documentElement).appendChild(m);
            }
            apply();
            document.addEventListener('DOMContentLoaded', apply);
        })();
        """
        return WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)
    }

    func refresh() {
        url = webView.url?.absoluteString ?? url
        title = webView.title ?? title
        isLoading = webView.isLoading
    }

    func setProfile(_ profile: UserAgentProfile) {
        self.profile = profile
        viewport = profile.viewportSize
        webView.customUserAgent = profile.userAgentString
        restoreViewportFrame()
    }

    func setViewport(width: Int, height: Int) {
        viewport = (width, height)
        restoreViewportFrame()
    }

    public func restoreViewportFrame() {
        webView.frame = CGRect(origin: webView.frame.origin, size: CGSize(width: viewport.width, height: viewport.height))
        layout()
    }

    private func layout() {
        #if canImport(UIKit)
        webView.setNeedsLayout()
        webView.layoutIfNeeded()
        #else
        webView.layoutSubtreeIfNeeded()
        #endif
    }

    func drainDialogs() -> String? {
        guard !dialogs.isEmpty else { return nil }
        defer { dialogs = [] }
        return "[Dialogs] The page opened \(dialogs.count) dialog(s), answered with a default:\n" + dialogs.joined(separator: "\n")
    }

    // MARK: - Bounded JavaScript

    struct JSEvalTimeout: Error {}

    /// Upstream's wall-clock bound on page scripts: a pinned page never
    /// returns from WebKit, so race it against a timer.
    func evaluate(_ js: String, timeout: TimeInterval = readActionTimeout) async throws -> Any? {
        try await withThrowingTaskGroup(of: Any?.self) { group in
            group.addTask { @MainActor in try await self.webView.evaluateJavaScript(js) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw JSEvalTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    func callAsync(_ js: String, timeout: TimeInterval = readActionTimeout) async throws -> Any? {
        try await withThrowingTaskGroup(of: Any?.self) { group in
            group.addTask { @MainActor in try await self.webView.callAsyncJavaScript(js, arguments: [:], contentWorld: .page) }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw JSEvalTimeout()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    // MARK: - Actions

    func navigate(to urlString: String?) async -> BrowserActionResult {
        guard let urlString, !urlString.isEmpty else { return .error("Missing 'url' parameter") }
        var normalized = urlString
        if !normalized.contains("://") { normalized = "https://\(normalized)" }
        guard let url = URL(string: normalized) else { return .error("Invalid URL: \(urlString)") }
        let scheme = url.scheme?.lowercased() ?? ""
        guard ["http", "https"].contains(scheme) else {
            return .error("Cannot navigate to \(scheme):// URLs. Only http:// and https:// are supported.")
        }
        webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.navigationTimeout))
        isLoading = true
        let timedOut = await waitForNavigation()
        refresh()
        isLoading = false
        let meta = await navigationMetadata()
        if timedOut {
            return BrowserActionResult(text: "Navigation did not complete within \(Int(Self.navigationTimeout))s — the page may be partially loaded or the renderer may be stalled. Content below reflects the current (possibly stale) state.\n\n\(meta)")
        }
        return BrowserActionResult(text: meta)
    }

    /// Waits for didFinish / didFail; true when the 30 s bound ran out first.
    private func waitForNavigation() async -> Bool {
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.navigationTimeout * 1_000_000_000))
            guard let self, let navigation = self.navigation else { return }
            self.navigation = nil
            navigation.resume()
        }
        let started = Date()
        await withCheckedContinuation { continuation in
            if let previous = navigation { previous.resume() }
            navigation = continuation
        }
        timer.cancel()
        return Date().timeIntervalSince(started) >= Self.navigationTimeout - 0.5
    }

    fileprivate func finishNavigation() {
        refresh()
        if let navigation {
            self.navigation = nil
            navigation.resume()
        }
    }

    private func pageGeometry() async -> (sx: Int, sy: Int, pw: Int, ph: Int) {
        guard let js = try? await evaluate(
            "JSON.stringify({sx:window.scrollX,sy:window.scrollY,pw:document.documentElement.scrollWidth,ph:document.documentElement.scrollHeight})"
        ) as? String, let data = js.data(using: .utf8),
            let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (0, 0, 0, 0) }
        return (info["sx"] as? Int ?? 0, info["sy"] as? Int ?? 0, info["pw"] as? Int ?? 0, info["ph"] as? Int ?? 0)
    }

    private func navigationMetadata() async -> String {
        let geometry = await pageGeometry()
        var lines = ["Navigated to \(webView.url?.absoluteString ?? url)"]
        if let title = webView.title, !title.isEmpty { lines.append("  Title: \(title)") }
        lines.append("  Viewport: \(viewport.width)x\(viewport.height)")
        if geometry.pw > 0 || geometry.ph > 0 { lines.append("  Page size: \(geometry.pw)x\(geometry.ph)") }
        lines.append("  Scroll position: (\(geometry.sx), \(geometry.sy))")
        return lines.joined(separator: "\n")
    }

    func screenshot(fullPage: Bool) async -> BrowserActionResult {
        var captureHeight = CGFloat(viewport.height)
        var originalHeight: CGFloat = 0
        var truncated = false
        if fullPage, let h = try? await evaluate(
            "Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0)"
        ) as? NSNumber, h.doubleValue > 0 {
            originalHeight = CGFloat(h.doubleValue)
            captureHeight = max(captureHeight, originalHeight)
            if captureHeight > Self.fullPageMaxHeight {
                captureHeight = Self.fullPageMaxHeight
                truncated = true
            }
        }
        let target = CGSize(width: CGFloat(viewport.width), height: captureHeight)
        let resized = abs(webView.frame.width - target.width) > 0.5 || abs(webView.frame.height - target.height) > 0.5
        if resized {
            webView.frame = CGRect(origin: webView.frame.origin, size: target)
            layout()
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
        defer { if resized { restoreViewportFrame() } }
        if fullPage {
            _ = try? await evaluate("""
            (async () => {
              const imgs = document.querySelectorAll('img[loading="lazy"]');
              imgs.forEach(i => { i.loading = 'eager'; });
              await new Promise(r => requestAnimationFrame(() => requestAnimationFrame(r)));
              return imgs.length;
            })()
            """)
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = CGRect(origin: .zero, size: target)
        do {
            let image = try await webView.takeSnapshot(configuration: configuration)
            guard let jpeg = Self.jpeg(image) else { return .error("Failed to encode screenshot as JPEG") }
            let geometry = await pageGeometry()
            var lines = ["Screenshot captured", "  URL: \(webView.url?.absoluteString ?? url)"]
            if let title = webView.title, !title.isEmpty { lines.append("  Title: \(title)") }
            lines.append("  Image: \(Int(image.size.width))x\(Int(image.size.height)) (\(jpeg.count / 1024)KB)")
            lines.append("  Viewport: \(viewport.width)x\(viewport.height)")
            if geometry.pw > 0 || geometry.ph > 0 { lines.append("  Page size: \(geometry.pw)x\(geometry.ph)") }
            lines.append("  Scroll position: (\(geometry.sx), \(geometry.sy))")
            if fullPage {
                lines.append("  Full page: true")
                if truncated { lines.append("  Truncated: true (original height \(Int(originalHeight))px capped at \(Int(Self.fullPageMaxHeight))px)") }
            }
            return BrowserActionResult(text: lines.joined(separator: "\n"), base64Image: jpeg.base64EncodedString())
        } catch {
            return .error("Screenshot failed: \(error.localizedDescription)")
        }
    }

    #if canImport(UIKit)
    static func jpeg(_ image: UIImage) -> Data? { image.jpegData(compressionQuality: 0.8) }
    #else
    static func jpeg(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }
    #endif

    /// Runs one of upstream's read scripts and formats its JSON.
    func evaluateAndReturn(_ js: String, async: Bool = false, format: ([String: Any]) -> String = BrowserUseFormat.formatJSONResult) async -> BrowserActionResult {
        do {
            let raw = async ? try await callAsync(js) : try await evaluate(js)
            if let string = raw as? String {
                if let data = string.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if let error = json["error"] as? String { return .error(error) }
                    return BrowserActionResult(text: format(json))
                }
                return BrowserActionResult(text: string)
            }
            return BrowserActionResult(text: String(describing: raw ?? "null"))
        } catch is JSEvalTimeout {
            return .error("Timed out after \(Int(Self.readActionTimeout))s reading the page: its JavaScript main thread appears to be blocked by a long-running script. Wait for it to finish, reload the page, or open a new tab.")
        } catch {
            return .error(BrowserJSErrorFormatter.message(error))
        }
    }

    func executeJS(_ script: String?) async -> BrowserActionResult {
        guard let script, !script.isEmpty else { return .error("execute_js requires 'script'") }
        do {
            let value = try await callAsync(BrowserUseFormat.wrapExecuteJSReturn(script), timeout: Self.executeJSTimeout)
            return BrowserActionResult(text: BrowserUseFormat.stringifyJSReturn(value))
        } catch is JSEvalTimeout {
            return .error("JavaScript timed out after \(Int(Self.executeJSTimeout))s. The script may be blocking the page's main thread or awaiting a promise that never settles. Simplify the script, or split long work into smaller calls.")
        } catch {
            return .error(BrowserJSErrorFormatter.message(error))
        }
    }

    /// Upstream's wait_for_dom_stable: a MutationObserver counter read every
    /// half second until the rate stops rising for three readings.
    func waitForDomStable(timeout: Int?) async -> BrowserActionResult {
        let limit = Double(timeout ?? 10)
        let cleanup = "if (window.__domStableObserver) { window.__domStableObserver.disconnect(); window.__domStableObserver = null; } return 'ok';"
        _ = try? await callAsync("""
        if (!window.__domStableObserver) {
            window.__domStableCounter = 0;
            window.__domStableObserver = new MutationObserver(function(mutations) {
                for (var i = 0; i < mutations.length; i++) {
                    window.__domStableCounter += mutations[i].addedNodes.length
                        + mutations[i].removedNodes.length
                        + (mutations[i].type === 'attributes' ? 1 : 0)
                        + (mutations[i].type === 'characterData' ? 1 : 0);
                }
            });
            window.__domStableObserver.observe(document.documentElement, {
                childList: true, subtree: true, attributes: true, characterData: true
            });
        }
        window.__domStableCounter = 0;
        return 'ok';
        """)
        let start = Date()
        var previous = Int.max
        var stableRuns = 0
        var samples: [Int] = []
        while true {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let elapsed = Date().timeIntervalSince(start)
            if elapsed >= limit {
                _ = try? await callAsync(cleanup)
                return BrowserActionResult(text: "DOM wait timed out after \(String(format: "%.1f", limit))s (still changing, \(samples.reduce(0, +)) total mutations in \(samples.count) samples)")
            }
            guard let raw = try? await callAsync("var c = window.__domStableCounter || 0; window.__domStableCounter = 0; return c;") else {
                return BrowserActionResult(text: "DOM stable (page context changed after \(String(format: "%.1f", elapsed))s)")
            }
            let count = (raw as? Int) ?? (raw as? Double).map(Int.init) ?? 0
            samples.append(count)
            stableRuns = count <= previous ? stableRuns + 1 : 0
            previous = count
            if stableRuns >= 3 {
                _ = try? await callAsync(cleanup)
                let settled = count == 0 ? "settled" : "gradient settled at \(count)/interval"
                return BrowserActionResult(text: "DOM stable after \(String(format: "%.1f", elapsed))s (\(samples.reduce(0, +)) total mutations, \(settled) over \(samples.count) samples)")
            }
        }
    }

    /// Upstream's post-action summary: what the DOM did in the few seconds
    /// after a click, type, scroll or hover, and whether the page changed.
    func settle(_ result: BrowserActionResult) async -> BrowserActionResult {
        let before = webView.url
        _ = try? await callAsync("""
        window.__postActionDom = { mutations: 0, addedTags: {}, removedCount: 0, textChanges: 0, attrChanges: 0, newTexts: [], urlBefore: location.href };
        var d = window.__postActionDom;
        window.__postActionObserver = new MutationObserver(function(muts) {
            for (var i = 0; i < muts.length; i++) {
                var m = muts[i];
                d.mutations++;
                if (m.type === 'childList') {
                    for (var j = 0; j < m.addedNodes.length; j++) {
                        var n = m.addedNodes[j];
                        if (n.nodeType === 1) {
                            d.addedTags[n.tagName] = (d.addedTags[n.tagName] || 0) + 1;
                            var txt = (n.innerText || '').trim();
                            if (txt.length > 5 && txt.length < 200 && d.newTexts.length < 5) d.newTexts.push(txt.substring(0, 100));
                        }
                    }
                    d.removedCount += m.removedNodes.length;
                } else if (m.type === 'characterData') { d.textChanges++; } else if (m.type === 'attributes') { d.attrChanges++; }
            }
        });
        window.__postActionObserver.observe(document.documentElement, { childList: true, subtree: true, attributes: true, characterData: true });
        return 'ok';
        """)
        var lastTotal = 0, lastDelta = Int.max, stableRuns = 0
        let start = Date()
        while Date().timeIntervalSince(start) < 5 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let raw = try? await callAsync("return window.__postActionDom ? window.__postActionDom.mutations : 0;") else { break }
            let total = (raw as? Int) ?? (raw as? Double).map(Int.init) ?? 0
            let delta = total - lastTotal
            stableRuns = delta <= lastDelta ? stableRuns + 1 : 0
            lastTotal = total
            lastDelta = delta
            if stableRuns >= 3 { break }
        }
        var text = result.text
        if let json = try? await callAsync("""
        if (window.__postActionObserver) { window.__postActionObserver.disconnect(); window.__postActionObserver = null; }
        var d = window.__postActionDom || {};
        return JSON.stringify({ mutations: d.mutations || 0, addedTags: d.addedTags || {}, removedCount: d.removedCount || 0,
            textChanges: d.textChanges || 0, attrChanges: d.attrChanges || 0, newTexts: d.newTexts || [],
            urlChanged: (location.href !== (d.urlBefore || '')), urlNow: location.href, titleNow: document.title });
        """) as? String, let data = json.data(using: .utf8),
           let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            text += "\n" + Self.domSummary(info)
        }
        refresh()
        if let before, let after = webView.url,
           before.absoluteString.components(separatedBy: "#").first != after.absoluteString.components(separatedBy: "#").first {
            text += "\n[URL Changed] Page navigated: \(before.absoluteString) -> \(after.absoluteString). Take a screenshot to see the current state before continuing."
        }
        return BrowserActionResult(text: text, success: result.success)
    }

    static func domSummary(_ info: [String: Any]) -> String {
        let mutations = info["mutations"] as? Int ?? 0
        if mutations == 0 { return "DOM: no changes detected" }
        var parts: [String] = []
        if info["urlChanged"] as? Bool == true, let now = info["urlNow"] as? String { parts.append("navigated to \(now)") }
        if let tags = info["addedTags"] as? [String: Int], !tags.isEmpty {
            parts.append("added: " + tags.sorted { $0.value > $1.value }.prefix(5).map { "\($0.value) \($0.key)" }.joined(separator: ", "))
        }
        let removed = info["removedCount"] as? Int ?? 0
        if removed > 0 { parts.append("\(removed) nodes removed") }
        let attr = info["attrChanges"] as? Int ?? 0, text = info["textChanges"] as? Int ?? 0
        if attr > 0 || text > 0 {
            parts.append([attr > 0 ? "\(attr) attr" : nil, text > 0 ? "\(text) text" : nil].compactMap { $0 }.joined(separator: "+") + " updates")
        }
        if let texts = info["newTexts"] as? [String], !texts.isEmpty { parts.append("new content: " + texts.prefix(3).joined(separator: " | ")) }
        if let title = info["titleNow"] as? String, !title.isEmpty { parts.append("title: \(title)") }
        return "DOM: \(mutations) mutations — \(parts.joined(separator: "; "))"
    }

    /// Cookie names and flags for the page's site; never their values.
    func cookies(keywords: [String]?, fuzzy: Bool) async -> BrowserActionResult {
        guard let host = webView.url?.host?.lowercased() else { return .error("No page is currently loaded") }
        let all = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let root = host.split(separator: ".").suffix(2).joined(separator: ".")
        var matching = all.filter {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain) || domain == root || domain.hasSuffix("." + root)
        }
        if let keywords, !keywords.isEmpty {
            let lowered = keywords.map { $0.lowercased() }
            matching = matching.filter { cookie in
                let name = cookie.name.lowercased()
                return fuzzy ? lowered.allSatisfy { name.contains($0) } : lowered.contains(name)
            }
        }
        guard !matching.isEmpty else { return BrowserActionResult(text: "No cookies for \(host).") }
        let lines = matching.map { c in
            "  \(c.name) — domain \(c.domain), path \(c.path)\(c.isSecure ? ", secure" : "")\(c.isHTTPOnly ? ", HttpOnly" : "")\(c.expiresDate.map { ", expires \(ISO8601DateFormatter().string(from: $0))" } ?? ", session")"
        }
        return BrowserActionResult(text: "\(matching.count) cookie(s) for \(host) (values are not shown to the Assistant):\n" + lines.joined(separator: "\n"))
    }

    func setCookies(_ cookies: [[String: Any]]?) async -> BrowserActionResult {
        guard let cookies, !cookies.isEmpty else { return .error("set_cookies requires a non-empty 'cookies' array") }
        guard let pageHost = webView.url?.host else { return .error("No page is currently loaded") }
        func value(_ dict: [String: Any], _ keys: [String]) -> Any? {
            for key in keys { if let v = dict[key] ?? dict.first(where: { $0.key.lowercased() == key.lowercased() })?.value { return v } }
            return nil
        }
        var written: [String] = []
        var failed: [String] = []
        for dict in cookies {
            guard let name = value(dict, ["name"]) as? String, let cookieValue = value(dict, ["value"]).map({ "\($0)" }) else {
                failed.append("an entry without name and value")
                continue
            }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: name, .value: cookieValue,
                .domain: (value(dict, ["domain"]) as? String) ?? pageHost,
                .path: (value(dict, ["path"]) as? String) ?? "/",
            ]
            if (value(dict, ["secure"]) as? Bool) == true { properties[.secure] = "TRUE" }
            if let expires = (value(dict, ["expires", "expirationDate"]) as? NSNumber)?.doubleValue {
                properties[.expires] = Date(timeIntervalSince1970: expires)
            }
            if (value(dict, ["http_only", "httpOnly"]) as? Bool) == true { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            guard let cookie = HTTPCookie(properties: properties) else {
                failed.append(name)
                continue
            }
            await webView.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
            written.append(name)
        }
        var text = "Set \(written.count) cookie(s)\(written.isEmpty ? "" : ": " + written.joined(separator: ", "))."
        if !failed.isEmpty { text += " Could not set: \(failed.joined(separator: ", "))." }
        return BrowserActionResult(text: text, success: !written.isEmpty)
    }

    /// fetch with the page's session (its cookies), returning the text.
    func fetch(_ urlString: String?) async -> BrowserActionResult {
        guard let urlString, !urlString.isEmpty else { return .error("fetch requires 'url' parameter") }
        guard webView.url != nil else { return .error("Open a page first: fetch runs with the current page's session.") }
        let script = """
        const r = await fetch(\(BrowserUseJS.jsQuote(urlString)), { credentials: 'include' });
        const type = r.headers.get('content-type') || '';
        const textual = /^text\\/|json|xml|javascript|csv/.test(type);
        const body = textual ? await r.text() : null;
        const size = textual ? body.length : (await r.arrayBuffer()).byteLength;
        return JSON.stringify({ status: r.status, url: r.url, type: type, size: size, body: body });
        """
        do {
            guard let raw = try await callAsync(script, timeout: Self.executeJSTimeout) as? String,
                  let data = raw.data(using: .utf8),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .error("fetch returned nothing") }
            var lines = ["Fetched \(json["url"] as? String ?? urlString)", "  Status: \(json["status"] ?? "?")",
                         "  Content-Type: \(json["type"] as? String ?? "")", "  Size: \(json["size"] ?? 0)"]
            if let body = json["body"] as? String {
                lines.append("")
                lines.append(body.count > 20000 ? String(body.prefix(20000)) + "\n[truncated at 20000 characters]" : body)
            } else {
                lines.append("  (binary content is not shown; Daypost does not save downloads)")
            }
            return BrowserActionResult(text: lines.joined(separator: "\n"), success: ((json["status"] as? Int) ?? 0) < 400)
        } catch is JSEvalTimeout {
            return .error("fetch timed out after \(Int(Self.executeJSTimeout))s")
        } catch {
            return .error(BrowserJSErrorFormatter.message(error))
        }
    }
}

extension AssistantBrowserTab: WKNavigationDelegate, WKUIDelegate {
    public nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { finishNavigation() }
    }

    public nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finishNavigation() }
    }

    public nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated { finishNavigation() }
    }

    public nonisolated func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        MainActor.assumeIsolated { refresh() }
    }

    /// target="_blank" and window.open load in the same tab.
    public nonisolated func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    public nonisolated func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable () -> Void) {
        MainActor.assumeIsolated {
            record("alert(\"\(message.prefix(200))\") → OK")
            completionHandler()
        }
    }

    public nonisolated func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (Bool) -> Void) {
        MainActor.assumeIsolated {
            record("confirm(\"\(message.prefix(200))\") → Cancel")
            completionHandler(false)
        }
    }

    public nonisolated func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor @Sendable (String?) -> Void) {
        MainActor.assumeIsolated {
            record("prompt(\"\(prompt.prefix(200))\") → null")
            completionHandler(nil)
        }
    }

    private func record(_ line: String) {
        if dialogs.count >= 20 { dialogs.removeFirst() }
        dialogs.append("  " + line)
    }
}

/// The agent's browser: a few tabs shared by every chat on this device.
@MainActor
@Observable
public final class AssistantBrowser {
    public private(set) var tabs: [AssistantBrowserTab] = []
    public var selectedTabID: Int?
    /// Profile for new tabs (Me › Assistant › Browser).
    public var defaultProfile: UserAgentProfile
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored let dataStore: WKWebsiteDataStore
    public static let maxTabs = 4

    public init(defaultProfile: UserAgentProfile = .mobileSafari, dataStore: WKWebsiteDataStore = .default()) {
        self.defaultProfile = defaultProfile
        self.dataStore = dataStore
    }

    public var selectedTab: AssistantBrowserTab? { tabs.first { $0.id == selectedTabID } ?? tabs.last }

    @discardableResult
    func newTab() -> AssistantBrowserTab {
        let tab = AssistantBrowserTab(id: nextID, profile: defaultProfile, dataStore: dataStore)
        nextID += 1
        tabs.append(tab)
        selectedTabID = tab.id
        return tab
    }

    public func closeTab(_ id: Int) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[index].webView.stopLoading()
        tabs.remove(at: index)
        if selectedTabID == id { selectedTabID = tabs.last?.id }
    }

    public func closeAll() {
        for tab in tabs { tab.webView.stopLoading() }
        tabs = []
        selectedTabID = nil
    }

    /// Clears cookies, storage and caches of the agent's browser.
    public func clearData() async {
        closeAll()
        await dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    static let visualChangeActions: Set<BrowserAction> = [.click, .type, .scroll, .hover]

    func listTabs() -> String {
        guard !tabs.isEmpty else { return "No tabs open. navigate opens one." }
        return "Open tabs:\n" + tabs.map { tab in
            "  [\(tab.id)]\(tab.id == selectedTab?.id ? " (current)" : "") \(tab.title.isEmpty ? "(untitled)" : tab.title) — \(tab.url.isEmpty ? "about:blank" : tab.url)"
        }.joined(separator: "\n")
    }

    func execute(_ input: BrowserActionInput) async -> BrowserActionResult {
        switch input.action {
        case .listTabs:
            return BrowserActionResult(text: listTabs())
        case .newTab:
            guard tabs.count < Self.maxTabs else { return .error("At most \(Self.maxTabs) tabs; close one with close_tab first.\n\(listTabs())") }
            let tab = newTab()
            var result = input.url.map { _ in BrowserActionResult(text: "") } ?? BrowserActionResult(text: "Opened tab \(tab.id).")
            if input.url != nil { result = await tab.navigate(to: input.url) }
            result.tabId = tab.id
            return result
        case .closeTab:
            guard let id = input.tabId ?? selectedTab?.id, tabs.contains(where: { $0.id == id }) else {
                return .error("No such tab.\n\(listTabs())")
            }
            closeTab(id)
            return BrowserActionResult(text: "Closed tab \(id).\n\(listTabs())")
        default:
            break
        }
        let tab: AssistantBrowserTab
        if let id = input.tabId {
            guard let found = tabs.first(where: { $0.id == id }) else { return .error("Tab \(id) is not open.\n\(listTabs())") }
            tab = found
        } else if let current = selectedTab {
            tab = current
        } else {
            tab = newTab()
        }
        selectedTabID = tab.id
        var result: BrowserActionResult
        switch input.action {
        case .navigate: result = await tab.navigate(to: input.url)
        case .screenshot: result = await tab.screenshot(fullPage: input.fullPage ?? false)
        case .click:
            if let selector = input.selector {
                result = await tab.evaluateAndReturn(BrowserUseJS.click(selector: selector))
            } else if let x = input.coordinateX, let y = input.coordinateY {
                result = await tab.evaluateAndReturn(BrowserUseJS.clickCoordinate(x: x, y: y))
            } else {
                result = .error("click requires 'selector' or 'coordinate_x'/'coordinate_y'")
            }
        case .type:
            guard let selector = input.selector else { return .error("type requires 'selector'") }
            guard let text = input.text else { return .error("type requires 'text'") }
            result = await tab.evaluateAndReturn(BrowserUseJS.type(selector: selector, text: text))
        case .getText: result = await tab.evaluateAndReturn(BrowserUseJS.getText(selector: input.selector))
        case .getReadable: result = await tab.evaluateAndReturn(BrowserUseJS.getReadable())
        case .scroll:
            result = await tab.evaluateAndReturn(BrowserUseJS.scroll(direction: input.direction ?? .down, amount: input.amount ?? 500, selector: input.selector), async: true)
        case .scrollAndCollect:
            result = await tab.evaluateAndReturn(
                BrowserUseJS.scrollAndCollect(direction: input.direction ?? .down, amount: input.amount ?? 500,
                                              scrollCount: min(input.scrollCount ?? 10, 20), selector: input.selector, itemSelector: input.itemSelector),
                async: true, format: BrowserUseFormat.formatScrollAndCollectResult)
        case .getPageInfo: result = await tab.evaluateAndReturn(BrowserUseJS.getPageInfo())
        case .executeJS: result = await tab.executeJS(input.script)
        case .findElements:
            guard let selector = input.selector else { return .error("find_elements requires 'selector'") }
            result = await tab.evaluateAndReturn(BrowserUseJS.findElements(selector: selector))
        case .hover:
            guard let selector = input.selector else { return .error("hover requires 'selector'") }
            result = await tab.evaluateAndReturn(BrowserUseJS.hover(selector: selector))
        case .getBackbone:
            result = await tab.evaluateAndReturn(BrowserUseJS.getBackbone(maxDepth: input.maxDepth ?? 5), format: BrowserUseFormat.formatBackboneResult)
        case .setUserAgent:
            guard let profile = input.userAgent, profile != .custom else {
                return .error(UserAgentProfile.invalidArgumentMessage(raw: input.userAgentRaw))
            }
            tab.setProfile(profile)
            result = BrowserActionResult(text: "Tab \(tab.id) now uses \(profile.displayName) (\(profile.viewportSize.width)x\(profile.viewportSize.height)). Reload or navigate to apply it to the page.")
        case .setViewport:
            if input.viewportReset == true {
                tab.setViewport(width: tab.profile.viewportSize.width, height: tab.profile.viewportSize.height)
            } else {
                guard let width = input.viewportWidth, let height = input.viewportHeight, (200...4096).contains(width), (200...8192).contains(height) else {
                    return .error("set_viewport needs viewport_width (200–4096) and viewport_height (200–8192), or reset=true")
                }
                tab.setViewport(width: width, height: height)
            }
            result = BrowserActionResult(text: "Viewport of tab \(tab.id): \(tab.viewport.width)x\(tab.viewport.height)")
        case .fetch: result = await tab.fetch(input.url)
        case .getCookies: result = await tab.cookies(keywords: input.keywords, fuzzy: input.fuzzy ?? true)
        case .setCookies: result = await tab.setCookies(input.cookies)
        case .waitForDomStable: result = await tab.waitForDomStable(timeout: input.timeout)
        case .listTabs, .newTab, .closeTab: return .error("unreachable")
        }
        if result.success, Self.visualChangeActions.contains(input.action) {
            result = await tab.settle(result)
        }
        tab.refresh()
        if let dialogs = tab.drainDialogs() { result.text += "\n" + dialogs }
        result.tabId = tab.id
        result.pageURL = tab.url
        return result
    }
}
