// Me › Assistant › MCP Servers. Adapted from OpenMinis's Views/MCP
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): MCPIntegrationsView (the
// list, the tools sheet), MCPFormSheet (name, URL, headers, note, OAuth) and
// MCPJSONImportSheet (paste, parse, preview, import). Daypost adds a consent
// choice per tool (Ask / Allow / Off) and connects over HTTP only: a STDIO
// server from an import is kept but shown as not runnable here.
import AuthenticationServices
import LocalJournalCore
import SwiftUI

struct AssistantMCPServersView: View {
    private var store: MCPStore { AssistantHub.shared.mcp }
    @State private var adding = false
    @State private var importing = false

    var body: some View {
        List {
            if store.servers.isEmpty {
                ContentUnavailableView {
                    Label("No MCP Servers", systemImage: "server.rack")
                } description: {
                    Text("Add an MCP server to give the Assistant extra tools. Tap + to add one or import a JSON config.")
                }
            }
            ForEach(store.servers) { server in
                NavigationLink {
                    AssistantMCPServerView(serverID: server.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.id).font(.body.weight(.semibold))
                            Text(server.isHTTP ? server.transportSummary : "Command servers cannot run in Daypost")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            if store.needsSignIn(server.id) {
                                Label("Needs sign-in", systemImage: "key")
                                    .font(.caption).foregroundStyle(.orange)
                                    .accessibilityIdentifier("mcp-needs-sign-in-\(server.id)")
                            }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(get: { server.enabled }, set: { _ in store.toggle(id: server.id) }))
                            .labelsHidden()
                            .accessibilityIdentifier("mcp-toggle-\(server.id)")
                    }
                }
                .accessibilityIdentifier("mcp-server-\(server.id)")
            }
            .onDelete { offsets in
                for index in offsets { store.delete(id: store.servers[index].id) }
            }
            Section {
            } footer: {
                Text("The Assistant sees the enabled servers' names and notes, lists their tools when it needs them, and asks before each call unless you set a tool to Allow. Server addresses, headers and sign-ins stay on this device.")
            }
        }
        .navigationTitle("MCP Servers")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Add Server", systemImage: "plus") { adding = true }
                        .accessibilityIdentifier("mcp-add")
                    Button("Import JSON", systemImage: "doc.on.clipboard") { importing = true }
                        .accessibilityIdentifier("mcp-import")
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityIdentifier("mcp-add-menu")
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack { AssistantMCPFormView(editing: nil) { adding = false } }.aiSheetSize()
        }
        .sheet(isPresented: $importing) {
            NavigationStack { AssistantMCPImportView { importing = false } }.aiSheetSize()
        }
    }
}

// MARK: - One server: status, tools and their consent

struct AssistantMCPServerView: View {
    let serverID: String
    private var store: MCPStore { AssistantHub.shared.mcp }
    @Environment(\.dismiss) private var dismiss
    @State private var loading = false
    @State private var error: String?
    @State private var editing = false
    @State private var copied = false

    private var server: MCPServerConfig? { store.server(serverID) }

    var body: some View {
        Form {
            if let server {
                Section {
                    LabeledContent("Address", value: server.transportSummary)
                    if let note = server.note, !note.isEmpty { LabeledContent("Note", value: note) }
                    if server.oauth != nil {
                        LabeledContent("Sign-in", value: store.oauth.isAuthorized(server: server.id) ? "Signed in" : "Not signed in")
                    }
                    Button("Edit") { editing = true }.accessibilityIdentifier("mcp-edit")
                    Button(copied ? "Copied" : "Copy JSON") {
                        PlatformOpen.copyText(MCPImport.export(server) ?? "")
                        copied = true
                    }
                }

                Section {
                    if loading {
                        HStack { ProgressView(); Text("Reconnecting and fetching tools…") }
                    } else if let error {
                        Text(error).foregroundStyle(.red).accessibilityIdentifier("mcp-error")
                    }
                    let tools = store.tools[serverID] ?? []
                    if tools.isEmpty, !loading, error == nil {
                        Text("Tap Refresh to fetch this server's tools.").foregroundStyle(.secondary)
                    }
                    ForEach(tools) { tool in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(tool.name).font(.body.monospaced())
                            if !tool.description.isEmpty {
                                Text(tool.description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Picker("Consent", selection: permission(tool.name)) {
                                Text("Ask").tag(MCPToolPermission.ask)
                                Text("Allow").tag(MCPToolPermission.allow)
                                Text("Off").tag(MCPToolPermission.off)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("mcp-tool-\(tool.name)")
                        }
                    }
                } header: {
                    HStack {
                        Text("Tools")
                        Spacer()
                        Button("Refresh") { Task { await refresh() } }
                            .font(.caption).disabled(loading || !server.isHTTP)
                            .accessibilityIdentifier("mcp-refresh")
                    }
                } footer: {
                    Text("Ask: the Assistant shows the call and its arguments and waits for you. Allow: it runs without asking. Off: never offered.")
                }

                Section {
                    Button("Delete Server", role: .destructive) {
                        dismiss()
                        store.delete(id: serverID)
                    }
                }
            } else {
                Text("This server was removed.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle(serverID)
        .sheet(isPresented: $editing) {
            NavigationStack { AssistantMCPFormView(editing: server) { editing = false } }.aiSheetSize()
        }
    }

    private func permission(_ tool: String) -> Binding<MCPToolPermission> {
        Binding { store.permission(tool: tool, server: serverID) } set: { store.setPermission($0, tool: tool, server: serverID) }
    }

    private func refresh() async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            try await store.refreshTools(server: serverID)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Add / edit (MCPFormSheet)

struct AssistantMCPFormView: View {
    let editing: MCPServerConfig?
    var onDone: () -> Void

    private var store: MCPStore { AssistantHub.shared.mcp }
    @Environment(\.webAuthenticationSession) private var webAuthentication
    @State private var name = ""
    @State private var url = ""
    @State private var note = ""
    @State private var headers: [Pair] = []
    @State private var authMode = AuthMode.none
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var authorizationEndpoint = ""
    @State private var tokenEndpoint = ""
    @State private var scopes = ""
    @State private var redirectURI = ""
    @State private var working = false
    @State private var message: String?
    @State private var loaded = false

    struct Pair: Identifiable {
        let id = UUID()
        var key: String
        var value: String
    }

    enum AuthMode: String, CaseIterable {
        case none = "None"
        case automatic = "Sign in (automatic)"
        case manual = "Sign in (my client ID)"
    }

    var body: some View {
        Form {
            Section {
                TextField("Server name", text: $name)
                    .mcpPlainEntry()
                    .accessibilityIdentifier("mcp-form-name")
            }
            Section("Server URL") {
                TextField("https://…", text: $url)
                    .mcpPlainEntry()
                    .accessibilityIdentifier("mcp-form-url")
            }
            Section {
                ForEach($headers) { $pair in
                    HStack {
                        TextField("Header", text: $pair.key).mcpPlainEntry()
                        SecureField("Value", text: $pair.value)
                    }
                }
                .onDelete { headers.remove(atOffsets: $0) }
                Button("Add Header") { headers.append(Pair(key: "", value: "")) }
            } header: {
                Text("Headers")
            } footer: {
                Text("For example Authorization: Bearer … Kept on this device only.")
            }
            Section {
                Picker("Authorization", selection: $authMode) {
                    ForEach(AuthMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .accessibilityIdentifier("mcp-form-auth")
                if authMode == .manual {
                    TextField("Client ID", text: $clientID).mcpPlainEntry()
                    SecureField("Client Secret (optional)", text: $clientSecret)
                    TextField("Authorization Endpoint (https://…/authorize)", text: $authorizationEndpoint)
                        .mcpPlainEntry()
                    TextField("Token Endpoint (https://…/token)", text: $tokenEndpoint)
                        .mcpPlainEntry()
                    TextField("Scopes (space-separated)", text: $scopes).mcpPlainEntry()
                    TextField(MCPOAuth.defaultRedirectURI, text: $redirectURI)
                        .mcpPlainEntry()
                }
                if authMode != .none {
                    Button(working ? "Signing in…" : "Save and Sign In") { Task { await signIn() } }
                        .disabled(working || name.isEmpty || url.isEmpty)
                        .accessibilityIdentifier("mcp-form-signin")
                    if let editing, store.oauth.isAuthorized(server: editing.id) {
                        Button("Sign Out", role: .destructive) {
                            store.oauth.signOut(server: editing.id)
                            message = "Signed out."
                        }
                    }
                }
                if let message { Text(message).font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("mcp-form-message") }
            } header: {
                Text("Authentication")
            } footer: {
                Text("Automatic: Daypost finds the server's sign-in and registers itself there as its own app (OAuth with PKCE). My client ID: an OAuth client you created for \(MCPOAuth.defaultRedirectURI). Tokens stay in this device's Keychain; other devices sign in separately.")
            }
            Section("Note (shown to the Assistant)") {
                TextField("Optional description", text: $note, axis: .vertical)
                    .accessibilityIdentifier("mcp-form-note")
            }
        }
        .navigationTitle(editing == nil ? "Add Server" : "Edit Server")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { if save() { onDone() } }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || url.isEmpty)
                    .accessibilityIdentifier("mcp-form-save")
            }
        }
        .onAppear(perform: load)
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let editing else { return }
        name = editing.id
        url = editing.url ?? ""
        note = editing.note ?? ""
        headers = (editing.headers ?? [:]).sorted { $0.key < $1.key }.map { Pair(key: $0.key, value: $0.value) }
        if let oauth = editing.oauth {
            authMode = oauth.mode == "dynamic" ? .automatic : .manual
            clientID = oauth.clientId
            authorizationEndpoint = oauth.authorizationEndpoint
            tokenEndpoint = oauth.tokenEndpoint
            scopes = oauth.scopes ?? ""
            redirectURI = oauth.redirectURI ?? ""
            clientSecret = store.oauth.clientSecret(server: editing.id) ?? ""
        }
    }

    private var config: MCPServerConfig {
        var server = editing ?? MCPServerConfig(id: "")
        server.id = name.trimmingCharacters(in: .whitespaces)
        server.url = url.trimmingCharacters(in: .whitespaces)
        server.note = note.isEmpty ? nil : note
        let pairs = headers.filter { !$0.key.trimmingCharacters(in: .whitespaces).isEmpty }
        server.headers = pairs.isEmpty ? nil : Dictionary(pairs.map { ($0.key.trimmingCharacters(in: .whitespaces), $0.value) }) { _, new in new }
        switch authMode {
        case .none: server.oauth = nil
        case .automatic: server.oauth = editing?.oauth?.mode == "dynamic" ? editing?.oauth : MCPOAuthConfig(mode: "dynamic")
        case .manual:
            server.oauth = MCPOAuthConfig(
                mode: "static", clientId: clientID.trimmingCharacters(in: .whitespaces),
                authorizationEndpoint: authorizationEndpoint.trimmingCharacters(in: .whitespaces),
                tokenEndpoint: tokenEndpoint.trimmingCharacters(in: .whitespaces),
                scopes: scopes.isEmpty ? nil : scopes, redirectURI: redirectURI.isEmpty ? nil : redirectURI
            )
        }
        return server
    }

    @discardableResult
    private func save() -> Bool {
        let server = config
        if let parsed = URL(string: server.url ?? ""), let refusal = MCPHTTPTransport.refusal(for: parsed) {
            message = refusal
            return false
        }
        if editing?.id != server.id, store.server(server.id) != nil {
            message = "A server named \(server.id) already exists."
            return false
        }
        store.update(server, renamedFrom: editing?.id)
        if authMode == .manual { store.oauth.setClientSecret(clientSecret, server: server.id) }
        return true
    }

    private func signIn() async {
        guard save() else { return }
        working = true
        defer { working = false }
        var server = config
        do {
            var oauth = server.oauth ?? MCPOAuthConfig()
            if authMode == .automatic {
                oauth = try await MCPOAuth.discover(serverURL: server.url ?? "", clients: store.oauth).config
                server.oauth = oauth
                store.update(server)
            }
            let attempt = try MCPOAuth.start(oauth, serverURL: server.url)
            let callback = try await webAuthentication.authenticate(
                using: attempt.url, callbackURLScheme: attempt.callbackScheme, preferredBrowserSession: .shared
            )
            let code = try MCPOAuth.code(from: callback, for: attempt)
            let tokens = try await MCPOAuth.exchange(code: code, attempt: attempt, oauth: oauth, clientSecret: store.oauth.clientSecret(server: server.id))
            store.oauth.save(tokens, server: server.id)
            message = "Signed in."
            try? await store.refreshTools(server: server.id)
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            message = nil
        } catch MCPOAuth.OAuthError.dcrUnsupported {
            authMode = .manual
            message = MCPOAuth.OAuthError.dcrUnsupported(issuer: "").localizedDescription
        } catch {
            message = error.localizedDescription
        }
    }
}

// MARK: - Import (MCPJSONImportSheet)

struct AssistantMCPImportView: View {
    var onDone: () -> Void
    @State private var text = ""
    @State private var parsed: [MCPServerConfig] = []
    @State private var error: String?

    var body: some View {
        Form {
            Section("Paste MCP JSON") {
                TextEditor(text: $text)
                    .font(.footnote.monospaced())
                    .frame(minHeight: 160)
                    .mcpPlainEntry()
                    .accessibilityIdentifier("mcp-import-text")
            }
            if let error {
                Section { Text(error).foregroundStyle(.red) }
            }
            if !parsed.isEmpty {
                Section("Preview") {
                    ForEach(parsed) { server in
                        VStack(alignment: .leading) {
                            Text(server.id).font(.body.weight(.semibold))
                            Text(server.isHTTP ? server.transportSummary : "Command server: kept, but cannot run in Daypost")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Import JSON")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
            ToolbarItem(placement: .confirmationAction) {
                if parsed.isEmpty {
                    Button("Parse") {
                        do {
                            parsed = try MCPImport.parse(text)
                            error = nil
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                    .accessibilityIdentifier("mcp-import-parse")
                } else {
                    Button("Import") {
                        parsed.forEach(AssistantHub.shared.mcp.add)
                        onDone()
                    }
                    .accessibilityIdentifier("mcp-import-commit")
                }
            }
        }
        .onChange(of: text) { parsed = [] }
    }
}

private extension View {
    /// Names, addresses and keys are typed exactly.
    func mcpPlainEntry() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        self.autocorrectionDisabled()
        #endif
    }
}

/// Upstream's SessionMCPsView: which MCP servers this chat may use; a
/// switch that differs from the server's own is kept for this chat only.
struct AssistantChatMCPView: View {
    let chat: AssistantChat
    var onClose: () -> Void
    private var mcp: MCPStore { AssistantHub.shared.mcp }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(mcp.servers.filter(\.isHTTP)) { server in
                        Toggle(isOn: Binding(
                            get: { MCPStore.isEnabled(server, overrides: chat.conversation.mcpOverrides) },
                            set: { AssistantHub.shared.setChatMCP(server.id, enabled: $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(server.id)
                                if chat.conversation.mcpOverrides?[server.id] != nil {
                                    Text(server.enabled ? "Off for this chat" : "On for this chat")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if let note = server.note, !note.isEmpty {
                                    Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                            }
                        }
                        .accessibilityIdentifier("chat-mcp-\(server.id)")
                    }
                } footer: {
                    Text("Switches here change this chat only; other chats follow each server's own switch in Me › Assistant › MCP Servers.")
                }
            }
            .navigationTitle("MCP Servers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: onClose) }
            }
        }
    }
}
