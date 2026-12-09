// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `WebApp/WebAppWebViewController.swift` (a full-screen
// WKWebView for one saved HTML file: loaded with
// loadFileURL(_:allowingReadAccessTo:) its folder, navigation kept to
// file: inside that folder and about:, website data walled off per web app,
// no script message handlers) and `WebAppAddToHomeSheet.swift` (title from
// the page, edited before saving). Adapted for Daypost: upstream pins a tile
// through a launcher page on its own website that carries the chat id and
// file path in its URL; Daypost keeps everything on the device: the web app
// is opened by the "Open Web App" Shortcuts action, which the person adds to
// the Home Screen from Shortcuts. The list lives in the Assistant's Files.
import LocalJournalCore
import SwiftUI
import WebKit

/// Files › Web Apps: the saved pages.
struct AssistantWebAppsSection: View {
    @State private var apps = AssistantHub.shared.webApps.all()
    @State private var renaming: AssistantWebApp?
    @State private var newTitle = ""

    var body: some View {
        Section {
            if apps.isEmpty {
                Text("No web apps yet. Open an HTML file here and choose Save as Web App.")
                    .foregroundStyle(.secondary)
            }
            ForEach(apps) { app in
                Button {
                    AssistantHub.shared.openWebApp = app
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.title)
                            Text(app.path).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                        }
                    } icon: {
                        Image(systemName: "app.dashed")
                    }
                }
                .contextMenu {
                    Button("Rename") {
                        newTitle = app.title
                        renaming = app
                    }
                }
                .accessibilityIdentifier("webapp-\(app.title)")
            }
            .onDelete { offsets in
                for index in offsets { AssistantHub.shared.webApps.remove(apps[index].id) }
                reload()
            }
        } header: {
            Text("Web Apps")
        } footer: {
            #if os(iOS)
            Text("To put one on your Home Screen: in Shortcuts, make a shortcut with Daypost's Open Web App action and choose the web app, then use Add to Home Screen. It opens here, on this device.")
            #else
            Text("Pages the Assistant made, opened full size on this device.")
            #endif
        }
        .onAppear(perform: reload)
        .alert("Rename Web App", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $newTitle)
            Button("Rename") {
                if let renaming { AssistantHub.shared.webApps.rename(renaming.id, to: newTitle) }
                reload()
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func reload() { apps = AssistantHub.shared.webApps.all() }
}

/// Upstream's add sheet, without the launcher page: a title, then saved.
struct AssistantSaveWebAppSheet: View {
    let path: String
    let url: URL
    var onDone: () -> Void
    @State private var title = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title).accessibilityIdentifier("webapp-title")
                } footer: {
                    Text(path).font(.caption.monospaced())
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Save as Web App")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        AssistantHub.shared.webApps.save(title: title, path: path)
                        onDone()
                    }
                    .accessibilityIdentifier("webapp-save")
                }
            }
            .onAppear {
                title = AssistantWebApp.title(of: url) ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 240)
        #endif
    }
}

/// The web app, full screen.
struct AssistantWebAppScreen: View {
    let app: AssistantWebApp
    var onClose: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let url = AssistantHub.shared.workspace.resolve(app.path), FileManager.default.fileExists(atPath: url.path) {
                    AssistantWebAppWebView(app: app, url: url).ignoresSafeArea(edges: .bottom)
                } else {
                    ContentUnavailableView("This page is gone", systemImage: "questionmark.folder",
                                           description: Text("\(app.path) was moved or deleted."))
                }
            }
            .navigationTitle(app.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose).accessibilityIdentifier("webapp-done")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}

/// Upstream's web view rules: its folder only, no bridge, data per app.
struct AssistantWebAppWebView {
    let app: AssistantWebApp
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(root: url.deletingLastPathComponent()) }

    func makeWebView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: app.id)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        return view
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        let root: String
        init(root: URL) { self.root = root.standardizedFileURL.path }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            guard let target = action.request.url else { return decisionHandler(.cancel) }
            switch target.scheme?.lowercased() {
            case "about": decisionHandler(.allow)
            case "file": decisionHandler(target.standardizedFileURL.path.hasPrefix(root) ? .allow : .cancel)
            default: decisionHandler(.cancel)
            }
        }
    }
}

#if os(iOS)
extension AssistantWebAppWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
extension AssistantWebAppWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { makeWebView(context: context) }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
