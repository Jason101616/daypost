// Me › AI providers: every provider you added, in the order they are asked,
// and each one's key, model, status and what it may be sent. Laid out after
// OpenMinis's provider screens (ProviderInstancesView and
// ProviderInstanceDetailView, https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// written for Daypost on its own AI settings.
import LocalJournalCore
import SwiftUI
import UniformTypeIdentifiers

/// The providers, default first. Drag to change the order; whatever is first
/// is the default.
struct DiaryAIProvidersView: View {
    var onClose: () -> Void

    @State private var settings = DiaryAISettings.shared
    @State private var setup: DiaryAISetupModel?
    @State private var path: [DiaryAIProvider] = []
    @State private var signedOut = 0
    @State private var importing = false
    @State private var importNote: String?
    @State private var pendingImport: DiaryAIProviderShare?

    /// Account sign-ins this build turns on and this device holds.
    private var signIns: [DiaryAIVendorSignIn] {
        _ = signedOut
        return DiaryAIVendorSignIn.allCases.filter {
            DiaryAIVendorSignIns.configuration($0) != nil && DiaryAIVendorSignIns.tokens.token(for: $0) != nil
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                Section {
                    ForEach(settings.connectedProviders) { provider in
                        NavigationLink(value: provider) { row(provider) }
                            .accessibilityIdentifier("ai-provider-\(provider.rawValue)")
                    }
                    .onMove { source, destination in
                        var providers = settings.connectedProviders
                        providers.move(fromOffsets: source, toOffset: destination)
                        settings.reorder(providers)
                    }
                    Button {
                        setup = settings.setupModel(startingAt: .provider)
                    } label: {
                        Label("Add Provider", systemImage: "plus")
                    }
                    .accessibilityIdentifier("ai-providers-add")
                    Button {
                        importing = true
                    } label: {
                        Label("Import Provider Setup", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("ai-providers-import")
                } header: {
                    Text("Providers")
                } footer: {
                    Text("Drafts and trips ask the default provider. If it can't answer (key refused, out of quota, busy or offline), the next provider you allowed for that kind of request is asked. Drag to change the order.")
                }

                Section {
                    NavigationLink {
                        DiaryAIModelPickerView()
                    } label: {
                        LabeledContent("Models", value: settings.model)
                    }
                    .accessibilityIdentifier("ai-providers-models")
                } footer: {
                    Text("Search every provider's models, pick the one drafts use, Quick Test any of them, and see the fallback group.")
                }

                if !signIns.isEmpty {
                    Section("Accounts") {
                        ForEach(signIns) { vendor in
                            HStack {
                                Text(vendor.displayName)
                                Spacer()
                                Button("Sign Out", role: .destructive) {
                                    try? DiaryAIVendorSignIns.tokens.remove(vendor)
                                    signedOut += 1
                                }
                                .accessibilityIdentifier("ai-signout-\(vendor.rawValue)")
                            }
                        }
                    }
                }

                Section("Writing tone") {
                    Picker("Writing tone", selection: $settings.tone) {
                        Text("Plain").tag(DiaryDraftTone.plain)
                        Text("Warm").tag(DiaryDraftTone.warm)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .accessibilityIdentifier("settings-ai-tone")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("AI Providers")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done", action: onClose).accessibilityIdentifier("ai-manage-done")
                }
                #if os(iOS)
                if settings.connectedProviders.count > 1 {
                    ToolbarItem(placement: .primaryAction) { EditButton() }
                }
                #endif
            }
            .navigationDestination(for: DiaryAIProvider.self) { provider in
                DiaryAIProviderDetailView(provider: provider) { path.removeAll() }
            }
        }
        .sheet(item: $setup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in setup = nil }
                .aiSheetSize()
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let share = try DiaryAIProviderShare.parse(Data(contentsOf: url))
                if share.droppedCredential {
                    pendingImport = share
                    importNote = "The file carried a key or sign-in. Daypost left it out: add your own key to finish."
                } else {
                    setup = settings.setupModel(importing: share)
                }
            } catch DiaryAIProviderShare.ImportError.unsupported(let type) {
                importNote = "This file is for \(type), which Daypost does not support."
            } catch {
                importNote = "This file is not a provider setup."
            }
        }
        .alert("Provider Setup", isPresented: Binding(get: { importNote != nil }, set: { if !$0 { importNote = nil } })) {
            Button("OK", role: .cancel) {
                importNote = nil
                if let share = pendingImport { setup = settings.setupModel(importing: share) }
                pendingImport = nil
            }
        } message: {
            Text(importNote ?? "")
        }
        .onChange(of: settings.connectedProviders.isEmpty) { _, isEmpty in
            if isEmpty { onClose() }
        }
    }

    private func row(_ provider: DiaryAIProvider) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(settings.label(for: provider)).font(.body.weight(.semibold))
                Text(settings.model(for: provider)).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if provider == settings.provider { DiaryAIDefaultBadge() }
        }
        .accessibilityElement(children: .combine)
    }
}

struct DiaryAIDefaultBadge: View {
    var body: some View {
        Text("Default")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
            .foregroundStyle(Color.accentColor)
            .accessibilityIdentifier("ai-default-badge")
    }
}

/// One provider: key, model, address, status, what it may be sent, removal.
struct DiaryAIProviderDetailView: View {
    var provider: DiaryAIProvider
    var onRemoved: () -> Void

    private enum Check: Equatable {
        case idle, checking, connected
        case failed(String, detail: String?)
    }

    /// The kinds of request a provider can be sent, each agreed to on its own.
    private enum Use: Hashable, CaseIterable {
        case drafts, guideImports, planning, questions

        var purpose: TripAIPurpose? {
            switch self {
            case .drafts: nil
            case .guideImports: .importGuide
            case .planning: .plan
            case .questions: .ask
            }
        }

        var title: String {
            switch self {
            case .drafts: "Diary drafts"
            case .guideImports: "Trip guide imports"
            case .planning: "Trip planning"
            case .questions: "Trip questions"
            }
        }

        /// What one request carries, as the first-send screens say it.
        var sent: String {
            switch self {
            case .drafts:
                "place names and times from the day, photo and video times and place names (no images, file names or coordinates), and the entry's title and text"
            case .guideImports:
                "the text of the guide or the words read from the booking screenshots you import (no pictures, journal entries or location)"
            case .planning:
                "the destination, the number of days and your wishes"
            case .questions:
                "your question with the trip's title, destination, dates and place names (no coordinates, addresses, notes, booking numbers, journal entries or location)"
            }
        }

        var id: String {
            switch self {
            case .drafts: "drafts"
            case .guideImports: "import"
            case .planning: "plan"
            case .questions: "ask"
            }
        }
    }

    @State private var settings = DiaryAISettings.shared
    @State private var setup: DiaryAISetupModel?
    @State private var test: DiaryAISetupModel?
    @State private var check = Check.idle
    @State private var confirmingRemove = false
    @State private var removeFailed = false
    @State private var asking: Use?
    /// Key, address and model when an edit opened: a change runs the check.
    @State private var beforeEdit: [String?] = []
    @Environment(\.openURL) private var openURL

    private var isDefault: Bool { provider == settings.provider }
    private var label: String { settings.label(for: provider) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(label).font(.title3.weight(.semibold))
                    Spacer()
                    if isDefault { DiaryAIDefaultBadge() }
                }
                if !isDefault {
                    Button("Use as Default") { settings.makeDefault(provider) }
                        .accessibilityIdentifier("ai-provider-make-default")
                }
            } footer: {
                Text(isDefault
                    ? "Asked first for drafts and trips."
                    : "Asked when the providers above it can't answer, for what you allow below.")
            }

            Section {
                row("API key", settings.maskedKey(for: provider), id: "ai-manage-key") { open(.key) }
                if provider.needsBaseURL || settings.baseURL(for: provider) != nil {
                    row("Address", settings.address(for: provider), id: "ai-manage-address") { open(.key) }
                }
            } header: {
                Text("Credential")
            } footer: {
                if provider == .anthropic, let page = provider.keyPage {
                    Button("Use an API key from console.anthropic.com") { openURL(page) }
                        .font(.footnote)
                        .accessibilityIdentifier("ai-provider-anthropic-console")
                }
            }

            Section("Model") {
                row("Model", settings.model(for: provider), id: "ai-manage-model") { open(.model) }
            }

            Section("Status") {
                HStack(spacing: 10) {
                    Button(check == .checking ? "Checking…" : "Check connection") { checkConnection() }
                        .disabled(check == .checking)
                        .accessibilityIdentifier("ai-manage-check")
                    Button("Quick Test") { test = settings.setupModel(for: provider, startingAt: .model) }
                        .accessibilityIdentifier("ai-manage-test")
                }
                .buttonStyle(.bordered)
                status
            }

            Section {
                ForEach(Use.allCases, id: \.self) { use in
                    Toggle(use.title, isOn: consent(use))
                        .accessibilityIdentifier("ai-provider-allow-\(use.id)")
                }
            } header: {
                Text("May be sent")
            } footer: {
                Text("\(label) handles what it is sent under its own terms and bills your account. Daypost has no server in between. The default provider also shows exactly what is sent before its first request of each kind.")
            }

            Section {
                ShareLink(item: shareFile, preview: SharePreview(settings.share(provider).fileName)) {
                    Label("Share Provider Setup", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("ai-provider-share")
            } footer: {
                Text("A file with the address, format and models, so someone else can add this provider. Your key is never in it: they add their own.")
            }

            Section {
                Button("Remove Provider", role: .destructive) { confirmingRemove = true }
                    .accessibilityIdentifier("ai-manage-remove")
                if removeFailed {
                    Text("The Keychain did not remove the key.").font(.caption).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle(label)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $setup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in
                setup = nil
                check = .idle
                // Saved a new key, address or model: test it straight away.
                if !beforeEdit.isEmpty, editSnapshot != beforeEdit { checkConnection() }
            }
            .aiSheetSize()
        }
        .sheet(item: $test) { model in
            DiaryAIQuickTestView(model: model, modelID: settings.model(for: provider)) { test = nil }
                .aiSheetSize()
        }
        .confirmationDialog(
            "Remove your \(label) key from this device?",
            isPresented: $confirmingRemove,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                do {
                    try settings.disconnect(provider)
                    onRemoved()
                } catch {
                    removeFailed = true
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(settings.connectedProviders.count > 1 && isDefault
                ? "The next provider becomes the default."
                : "What you allowed it to be sent is forgotten too.")
        }
        .alert(
            asking.map { "Allow \(label) to receive \($0.title.lowercased())?" } ?? "",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
            presenting: asking
        ) { use in
            Button("Allow") { settings.setConsent(true, provider, to: use.purpose) }
                .accessibilityIdentifier("ai-provider-allow-confirm")
            Button("Cancel", role: .cancel) {}
        } message: { use in
            Text("Each request sends \(use.sent) to \(label), under your key.")
        }
    }

    /// The share file, written fresh to the temporary folder.
    private var shareFile: URL {
        let share = settings.share(provider)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(share.fileName)
        try? share.json().write(to: url, options: .atomic)
        return url
    }

    private func consent(_ use: Use) -> Binding<Bool> {
        Binding(
            get: { settings.hasConsented(provider, to: use.purpose) },
            set: { allowed in
                if allowed { asking = use } else { settings.setConsent(false, provider, to: use.purpose) }
            }
        )
    }

    private func open(_ step: DiaryAISetupModel.Step) {
        beforeEdit = editSnapshot
        setup = settings.setupModel(for: provider, startingAt: step)
    }

    private var editSnapshot: [String?] {
        [settings.key(for: provider), settings.baseURL(for: provider)?.absoluteString, settings.model(for: provider)]
    }

    private func row(_ title: String, _ value: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private var status: some View {
        switch check {
        case .idle, .checking:
            EmptyView()
        case .connected:
            Label("Connected.", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DiaryAIColors.good)
                .accessibilityIdentifier("ai-manage-status")
        case let .failed(message, detail):
            VStack(alignment: .leading, spacing: 4) {
                Label(message, systemImage: "exclamationmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DiaryAIColors.bad)
                    .accessibilityIdentifier("ai-manage-status")
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            }
        }
    }

    private func checkConnection() {
        let baseURL = settings.baseURL(for: provider)
        let key = settings.key(for: provider) ?? ""
        check = .checking
        Task {
            do {
                _ = try await DiaryAISetupChecker.check(provider, baseURL, key)
                check = .connected
            } catch {
                let failure = (error as? DiaryAIFailure)
                    ?? DiaryAIFailure((error as? DiaryDraftError) ?? .network(error.localizedDescription))
                check = .failed(
                    failure.error.message(providerName: label, model: settings.model(for: provider)),
                    detail: failure.detail
                )
            }
        }
    }
}
