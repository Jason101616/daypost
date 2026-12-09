// Written for Daypost, after OpenMinis's browser screens
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): `BrowserSheetView` (the
// agent's tabs, shown live, which the user can take over: address bar, back,
// forward, reload, close a tab) and `BrowserManagementView` (default user
// agent, clear browsing data), plus Daypost's switch for asking before the
// Assistant clicks, types or runs scripts on a page.
import SwiftUI
import WebKit
import LocalJournalCore

struct AssistantBrowserView: View {
    var onDone: () -> Void
    @State private var address = ""
    private var browser: AssistantBrowser { AssistantHub.shared.browser }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if browser.tabs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(browser.tabs) { tab in
                                Button {
                                    browser.selectedTabID = tab.id
                                } label: {
                                    Text(tab.title.isEmpty ? (URL(string: tab.url)?.host ?? "Tab \(tab.id)") : tab.title)
                                        .lineLimit(1)
                                        .frame(maxWidth: 140)
                                }
                                .buttonStyle(.bordered)
                                .tint(tab.id == browser.selectedTab?.id ? .accentColor : .secondary)
                                .accessibilityIdentifier("browser-tab-\(tab.id)")
                            }
                        }
                        .padding(.horizontal).padding(.vertical, 6)
                    }
                }
                if let tab = browser.selectedTab {
                    HStack(spacing: 12) {
                        Button { tab.webView.goBack() } label: { Image(systemName: "chevron.backward") }
                            .disabled(!tab.webView.canGoBack)
                            .accessibilityLabel("Back")
                        Button { tab.webView.goForward() } label: { Image(systemName: "chevron.forward") }
                            .disabled(!tab.webView.canGoForward)
                            .accessibilityLabel("Forward")
                        TextField("Address", text: $address)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .onSubmit { open(address, in: tab) }
                            .accessibilityIdentifier("browser-address")
                        Button { tab.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                            .accessibilityLabel("Reload")
                    }
                    .padding(.horizontal).padding(.bottom, 6)
                    .onAppear { address = tab.url }
                    .onChange(of: tab.url) { _, url in address = url }
                    .onChange(of: browser.selectedTabID) { _, _ in address = browser.selectedTab?.url ?? "" }
                    BrowserWebView(tab: tab)
                        .id(tab.id)
                        .accessibilityIdentifier("browser-page")
                } else {
                    ContentUnavailableView("No Pages Open", systemImage: "globe",
                                           description: Text("Pages the Assistant opens appear here. You can watch, sign in, or take over."))
                }
            }
            .navigationTitle(browser.selectedTab?.title.isEmpty == false ? browser.selectedTab!.title : "Browser")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onDone) }
                if let tab = browser.selectedTab {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close Tab") { browser.closeTab(tab.id) }
                            .accessibilityIdentifier("browser-close-tab")
                    }
                }
            }
        }
    }

    private func open(_ text: String, in tab: AssistantBrowserTab) {
        var value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        if !value.contains("://") { value = "https://" + value }
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        tab.webView.load(URLRequest(url: url))
    }
}

#if os(iOS)
private struct BrowserWebView: UIViewRepresentable {
    let tab: AssistantBrowserTab
    func makeCoordinator() -> AssistantBrowserTab { tab }
    func makeUIView(context: Context) -> WKWebView { tab.webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: AssistantBrowserTab) {
        // Back to the agent's viewport once the sheet stops stretching it.
        coordinator.restoreViewportFrame()
    }
}
#else
private struct BrowserWebView: NSViewRepresentable {
    let tab: AssistantBrowserTab
    func makeCoordinator() -> AssistantBrowserTab { tab }
    func makeNSView(context: Context) -> WKWebView { tab.webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: AssistantBrowserTab) {
        coordinator.restoreViewportFrame()
    }
}
#endif

struct AssistantBrowserSettingsView: View {
    @State private var enabled = AssistantHub.shared.preferences.browserEnabled
    @State private var asks = AssistantHub.shared.preferences.browserAsks
    @State private var desktop = AssistantHub.shared.preferences.browserDesktop
    @State private var clearing = false
    @State private var cleared = false

    var body: some View {
        Form {
            Section {
                Toggle("Let the Assistant use a browser", isOn: $enabled)
                    .onChange(of: enabled) { _, on in AssistantHub.shared.preferences.browserEnabled = on }
                    .accessibilityIdentifier("browser-enabled")
                Toggle("Ask before acting on pages", isOn: $asks)
                    .onChange(of: asks) { _, on in AssistantHub.shared.preferences.browserAsks = on }
                    .accessibilityIdentifier("browser-asks")
            } footer: {
                Text("The Assistant opens pages in its own browser inside Daypost, which you can watch and take over from the chat's ⋯ menu. With asking on, you approve each click, typed text, script and cookie before it happens. Pages it reads are sent to your AI provider.")
            }
            Section {
                Picker("New tabs open as", selection: $desktop) {
                    Text("Mobile Safari").tag(false)
                    Text("Desktop Safari").tag(true)
                }
                .onChange(of: desktop) { _, on in
                    AssistantHub.shared.preferences.browserDesktop = on
                    AssistantHub.shared.browser.defaultProfile = on ? .desktopSafari : .mobileSafari
                }
                .accessibilityIdentifier("browser-profile")
            }
            Section {
                Button("Clear Browsing Data", role: .destructive) { clearing = true }
                    .accessibilityIdentifier("browser-clear")
            } footer: {
                Text(cleared ? "Cleared." : "Closes the Assistant's tabs and removes its cookies, sign-ins and cached pages.")
            }
        }
        .navigationTitle("Browser")
        .confirmationDialog("Clear the Assistant's browsing data?", isPresented: $clearing, titleVisibility: .visible) {
            Button("Clear", role: .destructive) {
                Task {
                    await AssistantHub.shared.browser.clearData()
                    cleared = true
                }
            }
        } message: {
            Text("Signs out of every site the Assistant's browser is signed in to. This can't be undone.")
        }
    }
}
