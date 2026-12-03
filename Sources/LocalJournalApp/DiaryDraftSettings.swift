import Foundation
import LocalJournalCore
import Observation
import SwiftUI

enum TripAIPurpose: String, CaseIterable {
    case importGuide, plan
}

/// Choices for AI drafts. Preferences live in UserDefaults; keys live only
/// in the Keychain and are never held here.
@MainActor
@Observable
final class DiaryAISettings {
    static let shared = DiaryAISettings()

    private(set) var provider: DiaryAIProvider {
        didSet { defaults.set(provider.rawValue, forKey: "diaryAI.provider") }
    }
    var tone: DiaryDraftTone {
        didSet { defaults.set(tone.rawValue, forKey: "diaryAI.tone") }
    }
    private(set) var noticeAccepted: Bool {
        didSet { defaults.set(noticeAccepted, forKey: "diaryAI.notice.v1") }
    }
    private(set) var hasDrafted: Bool {
        didSet { defaults.set(hasDrafted, forKey: "diaryAI.drafted") }
    }
    var isChecklistHidden: Bool {
        didSet { defaults.set(isChecklistHidden, forKey: "diaryAI.checklistHidden") }
    }
    private var models: [DiaryAIProvider: String] = [:]
    private var addresses: [DiaryAIProvider: String] = [:]
    private var formats: [DiaryAIProvider: DiaryAIAPIFormat] = [:]
    /// A key was saved but no model has been chosen for it yet.
    private var pendingProviders: Set<DiaryAIProvider> = []
    private var consentedProviders: Set<DiaryAIProvider> = []
    private var tripConsents: Set<String> = []
    private var hasKey = false

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored let keys = DiaryAISetupChecker.isScripted ? DiaryAIKeyStore.inMemory() : DiaryAIKeyStore()

    private init() {
        // A scripted run starts from nothing, as its in-memory keys do.
        if DiaryAISetupChecker.isScripted {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("diaryAI.") {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        let defaults = UserDefaults.standard
        provider = defaults.string(forKey: "diaryAI.provider").flatMap(DiaryAIProvider.init) ?? .anthropic
        tone = defaults.string(forKey: "diaryAI.tone").flatMap(DiaryDraftTone.init) ?? .warm
        let consented = Set(DiaryAIProvider.allCases.filter { defaults.bool(forKey: Self.consentKey($0)) })
        consentedProviders = consented
        // Someone who agreed to a draft before this notice existed has seen it all.
        noticeAccepted = defaults.bool(forKey: "diaryAI.notice.v1") || !consented.isEmpty
        hasDrafted = defaults.bool(forKey: "diaryAI.drafted") || !consented.isEmpty
        isChecklistHidden = defaults.bool(forKey: "diaryAI.checklistHidden")
        for provider in DiaryAIProvider.allCases {
            models[provider] = defaults.string(forKey: Self.key("model", provider))
            addresses[provider] = defaults.string(forKey: Self.key("address", provider))
            formats[provider] = defaults.string(forKey: Self.key("format", provider)).flatMap(DiaryAIAPIFormat.init)
            if defaults.bool(forKey: Self.key("pending", provider)) { pendingProviders.insert(provider) }
            for purpose in TripAIPurpose.allCases {
                let key = Self.tripConsentKey(provider, purpose)
                if defaults.bool(forKey: key) { tripConsents.insert(key) }
            }
        }
        refreshKeyState()
    }

    var baseURL: URL? {
        guard provider.needsBaseURL || provider.acceptsCustomBase else { return nil }
        return DiaryAIBaseURL.parse(address)
    }

    var address: String { addresses[provider] ?? "" }
    var apiFormat: DiaryAIAPIFormat? {
        baseURL != nil && provider != .anthropic ? formats[provider] ?? .chatCompletions : nil
    }

    private var scope: String? { DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL) }

    /// A provider is added: a key is saved, or there is an address of your
    /// own, which may need none.
    var hasProvider: Bool {
        provider.needsBaseURL ? baseURL != nil : hasKey || scope != nil
    }

    /// Whether a draft can start without setup.
    var isEnabled: Bool { hasProvider && !pendingProviders.contains(provider) && !model.isEmpty }

    var checklist: DiaryAIChecklist {
        DiaryAIChecklist(hasProvider: hasProvider, hasModel: isEnabled, hasDrafted: hasDrafted)
    }

    /// Where setup picks up again.
    var resumeStep: DiaryAISetupModel.Step { hasProvider && !isEnabled ? .model : .provider }

    /// The key to send. An address of your own may need none.
    var activeKey: String? {
        keys.key(for: provider, scope: scope) ?? (provider.needsBaseURL || scope != nil ? "" : nil)
    }

    /// "sk-ant-••••6f2a": enough to tell two keys apart.
    var maskedKey: String {
        guard let key = keys.key(for: provider, scope: scope) else { return "None" }
        guard key.count >= 16 else { return "••••" }
        return "\(key.prefix(6))••••\(key.suffix(4))"
    }

    /// "Anthropic · claude-sonnet-5-5", or nil before setup.
    var summary: String? {
        isEnabled ? "\(provider.displayName) · \(model)" : nil
    }

    /// What the provider is called in a sentence.
    var providerLabel: String {
        provider.needsBaseURL || scope != nil ? (baseURL?.host() ?? provider.shortName) : provider.displayName
    }

    var model: String {
        let stored = models[provider]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? provider.defaultModel : stored
    }

    var hasConsented: Bool { consentedProviders.contains(provider) }

    func recordConsent() {
        consentedProviders.insert(provider)
        defaults.set(true, forKey: Self.consentKey(provider))
    }

    /// Guide imports and trip planning send different things than drafts, so
    /// each asks for itself.
    func hasConsented(to purpose: TripAIPurpose) -> Bool {
        tripConsents.contains(Self.tripConsentKey(provider, purpose))
    }

    func recordConsent(to purpose: TripAIPurpose) {
        let key = Self.tripConsentKey(provider, purpose)
        tripConsents.insert(key)
        defaults.set(true, forKey: key)
    }

    func recordDraft() { if !hasDrafted { hasDrafted = true } }

    private func saveKey(_ key: String, for provider: DiaryAIProvider, baseURL: URL?) throws {
        let scope = DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            try keys.removeKey(for: provider, scope: scope)
        } else {
            try keys.save(key, for: provider, scope: scope)
            Analytics.shared.log(.aiSetupStep(step: .keySaved))
        }
        // A working connection stays as it is until the new one is finished.
        // Otherwise the checklist shows this provider as added.
        if !isEnabled {
            self.provider = provider
            store(baseURL?.absoluteString, "address", provider)
            addresses[provider] = baseURL?.absoluteString
            pendingProviders.insert(provider)
            defaults.set(true, forKey: Self.key("pending", provider))
        }
        refreshKeyState()
    }

    /// Makes a finished setup the one drafts use.
    private func connect(_ connection: DiaryAIConnection) {
        let provider = connection.provider
        self.provider = provider
        addresses[provider] = connection.baseURL?.absoluteString
        store(connection.baseURL?.absoluteString, "address", provider)
        formats[provider] = connection.apiFormat
        store(connection.apiFormat?.rawValue, "format", provider)
        models[provider] = connection.model
        store(connection.model, "model", provider)
        pendingProviders.remove(provider)
        defaults.removeObject(forKey: Self.key("pending", provider))
        refreshKeyState()
    }

    /// Removes the key and forgets what was agreed for this provider. With no
    /// key left anywhere, the data notice is asked again.
    func disconnect() throws {
        try keys.removeKey(for: provider, scope: scope)
        consentedProviders.remove(provider)
        defaults.removeObject(forKey: Self.consentKey(provider))
        for purpose in TripAIPurpose.allCases {
            let key = Self.tripConsentKey(provider, purpose)
            tripConsents.remove(key)
            defaults.removeObject(forKey: key)
        }
        pendingProviders.remove(provider)
        defaults.removeObject(forKey: Self.key("pending", provider))
        models[provider] = nil
        addresses[provider] = nil
        formats[provider] = nil
        for name in ["model", "address", "format"] { store(nil, name, provider) }
        refreshKeyState()
        if DiaryAIProvider.allCases.allSatisfy({ keys.key(for: $0) == nil }) {
            noticeAccepted = false
            hasDrafted = false
        }
    }

    private func refreshKeyState() {
        hasKey = keys.key(for: provider, scope: scope) != nil
    }

    /// The setup flow wired to the real provider and the Keychain.
    func setupModel(startingAt step: DiaryAISetupModel.Step = .provider) -> DiaryAISetupModel {
        DiaryAISetupModel(
            dependencies: DiaryAISetupDependencies(
                check: { provider, baseURL, key in
                    do {
                        let models = try await DiaryAISetupChecker.check(provider, baseURL, key)
                        Analytics.shared.log(.aiSetupStep(step: .keyTestPassed))
                        return models
                    } catch {
                        if !(error is CancellationError) { Analytics.shared.log(.aiSetupStep(step: .keyTestFailed)) }
                        throw error
                    }
                },
                fallback: DiaryAISetupChecker.fallback,
                quickTest: DiaryAISetupChecker.quickTest,
                saveKey: { [self] provider, baseURL, key in try saveKey(key, for: provider, baseURL: baseURL) },
                loadKey: { [self] provider, baseURL in
                    keys.key(for: provider, scope: DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL))
                },
                commit: { [self] connection in connect(connection) },
                previousModels: { [self] provider, baseURL in
                    defaults.stringArray(forKey: Self.listKey(provider, baseURL)) ?? []
                },
                rememberModels: { [self] provider, baseURL, models in
                    defaults.set(models, forKey: Self.listKey(provider, baseURL))
                },
                needsNotice: { [self] in !noticeAccepted },
                acceptNotice: { [self] in noticeAccepted = true }
            ),
            provider: provider,
            baseURLText: address,
            apiFormat: formats[provider] ?? .chatCompletions,
            currentModel: isEnabled ? model : "",
            startingAt: step
        )
    }

    private func store(_ value: String?, _ name: String, _ provider: DiaryAIProvider) {
        if let value {
            defaults.set(value, forKey: Self.key(name, provider))
        } else {
            defaults.removeObject(forKey: Self.key(name, provider))
        }
    }

    private static func key(_ name: String, _ provider: DiaryAIProvider) -> String {
        "diaryAI.\(name).\(provider.rawValue)"
    }

    private static func listKey(_ provider: DiaryAIProvider, _ baseURL: URL?) -> String {
        key("list", provider) + "." + (DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL) ?? "")
    }

    private static func tripConsentKey(_ provider: DiaryAIProvider, _ purpose: TripAIPurpose) -> String {
        // Imports are at v2: booking screenshots joined what may be sent.
        let version = purpose == .importGuide ? 2 : 1
        return "tripAI.\(purpose.rawValue).consent.v\(version).\(provider.rawValue)"
    }

    /// Bump the version when what is sent changes, so people are asked again.
    private static func consentKey(_ provider: DiaryAIProvider) -> String {
        "diaryAI.consent.v1.\(provider.rawValue)"
    }
}

/// The provider calls the setup flow makes. Debug and UI-test builds can
/// answer from a script instead, so every state can be shown without an
/// account: launch with `LOCALJOURNAL_AI_STUB=1`, then the key typed picks
/// the answer (`invalid…`, `quota…`, `offline…`, `busy…`, `slow…`; anything
/// else works).
enum DiaryAISetupChecker {
    /// A scripted run keeps its keys in memory too: a UI-test host has no Keychain.
    static var isScripted: Bool {
        #if DEBUG || UI_TEST_SUPPORT
        ProcessInfo.processInfo.environment["LOCALJOURNAL_AI_STUB"] == "1"
        #else
        false
        #endif
    }

    static func check(_ provider: DiaryAIProvider, _ baseURL: URL?, _ key: String) async throws -> [String] {
        #if DEBUG || UI_TEST_SUPPORT
        if isScripted { return try await stubbed(provider, key) }
        #endif
        return try await DiaryDraftService().checkKeyReportingDetail(provider: provider, baseURL: baseURL, apiKey: key)
    }

    static func fallback(
        _ provider: DiaryAIProvider, _ baseURL: URL?, _ failed: Bool, _ previous: [String]
    ) async -> DiaryAIModelList {
        if isScripted {
            return DiaryAIModelFallback.decide(
                failed: failed, isThirdParty: DiaryAIModelFallback.isThirdParty(provider: provider, baseURL: baseURL),
                catalog: [], builtIn: provider.suggestedModels, previous: previous
            )
        }
        return await DiaryAIModelFallback().list(provider: provider, baseURL: baseURL, failed: failed, previous: previous)
    }

    static func quickTest(_ connection: DiaryAIConnection, _ key: String) async throws -> DiaryAIQuickTest {
        #if DEBUG || UI_TEST_SUPPORT
        if isScripted {
            try await Task.sleep(for: .milliseconds(700))
            return DiaryAIQuickTest(result: .success("Hello, and enjoy your first page."), seconds: 0.7)
        }
        #endif
        return try await DiaryDraftService().quickTest(
            provider: connection.provider, baseURL: connection.baseURL, apiFormat: connection.apiFormat,
            model: connection.model, apiKey: key
        )
    }

    #if DEBUG || UI_TEST_SUPPORT
    private static func stubbed(_ provider: DiaryAIProvider, _ key: String) async throws -> [String] {
        try await Task.sleep(for: .milliseconds(key.hasPrefix("slow") ? 120_000 : 700))
        if key.hasPrefix("invalid") {
            throw DiaryAIFailure(.invalidKey, detail: "HTTP 401: invalid x-api-key")
        }
        if key.hasPrefix("quota") { throw DiaryDraftError.quotaExhausted }
        if key.hasPrefix("offline") { throw DiaryDraftError.network("offline") }
        if key.hasPrefix("busy") { throw DiaryDraftError.rateLimited }
        switch provider {
        case .anthropic:
            return ["claude-haiku-5-5", "claude-opus-5-5", "claude-sonnet-5-5", "claude-sonnet-4-5", "claude-haiku-4-5",
                    "claude-opus-4-1", "claude-opus-4", "claude-sonnet-4", "claude-3-7-sonnet", "claude-3-5-haiku"]
        case .openAI: return ["gpt-6.2-sol", "gpt-6.2-astra", "gpt-5.1", "gpt-5-mini", "gpt-4.1", "text-embedding-3-large"]
        case .gemini: return ["gemini-3.8-flash", "gemini-2.5-flash", "gemini-2.5-pro"]
        case .openRouter: return ["anthropic/claude-sonnet-5.5", "openai/gpt-6.2-sol", "meta-llama/llama-4-maverick"]
        case .xAI: return ["grok-4.7", "grok-4.6"]
        case .kimi: return ["kimi-k3", "kimi-k2.7-code"]
        case .custom: return ["deepseek-chat", "deepseek-reasoner", "llama3.2"]
        }
    }
    #endif
}

/// Settings: one row that says what is connected and opens the details.
struct DiaryAISettingsSection: View {
    @State private var settings = DiaryAISettings.shared
    @State private var setup: DiaryAISetupModel?
    @State private var managing = false

    var body: some View {
        GroupBox("AI Diary Draft") {
            Button {
                if settings.isEnabled {
                    managing = true
                } else {
                    setup = settings.setupModel(startingAt: settings.resumeStep)
                }
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(settings.summary ?? "Set up AI")
                            .font(.body.weight(.semibold))
                            .multilineTextAlignment(.leading)
                        Text(settings.isEnabled ? "Connected" : "Your own key, billed by your provider")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier(settings.isEnabled ? "settings-ai-summary" : "settings-ai-setup")
        }
        .sheet(item: $setup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in setup = nil }
                .aiSheetSize()
        }
        .sheet(isPresented: $managing) {
            DiaryAIManageView { managing = false }
                .aiSheetSize()
        }
    }
}

/// The connection in detail: change a part of it, check it, or remove it.
struct DiaryAIManageView: View {
    var onClose: () -> Void

    private enum Check: Equatable {
        case idle, checking, connected
        case failed(String, detail: String?)
    }

    @State private var settings = DiaryAISettings.shared
    @State private var setup: DiaryAISetupModel?
    @State private var test: DiaryAISetupModel?
    @State private var check = Check.idle
    @State private var confirmingRemove = false
    @State private var removeFailed = false

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("AI Diary Draft").font(.headline)
                HStack {
                    Button("Done", action: onClose).accessibilityIdentifier("ai-manage-done")
                    Spacer()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .overlay(alignment: .bottom) { Divider() }
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    row("Provider", settings.providerLabel, id: "ai-manage-provider") { open(.provider) }
                    row("Model", settings.model, id: "ai-manage-model") { open(.model) }
                    row("API key", settings.maskedKey, id: "ai-manage-key") { open(.key) }
                    Picker("Writing tone", selection: $settings.tone) {
                        Text("Plain").tag(DiaryDraftTone.plain)
                        Text("Warm").tag(DiaryDraftTone.warm)
                    }
                    .pickerStyle(.segmented)
                    .padding(.vertical, 10)
                    .accessibilityIdentifier("settings-ai-tone")

                    HStack(spacing: 10) {
                        Button(check == .checking ? "Checking…" : "Check connection") { checkConnection() }
                            .disabled(check == .checking)
                            .accessibilityIdentifier("ai-manage-check")
                        Button("Quick Test") { test = settings.setupModel(startingAt: .model) }
                            .accessibilityIdentifier("ai-manage-test")
                    }
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
                    status

                    Button("Remove key and consent", role: .destructive) { confirmingRemove = true }
                        .padding(.top, 24)
                        .accessibilityIdentifier("ai-manage-remove")
                    if removeFailed {
                        Text("The Keychain did not remove the key.").font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .sheet(item: $setup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in
                setup = nil
                check = .idle
            }
            .aiSheetSize()
        }
        .sheet(item: $test) { model in
            DiaryAIQuickTestView(model: model, modelID: settings.model) { test = nil }
                .aiSheetSize()
        }
        .confirmationDialog(
            "Remove your \(settings.providerLabel) key from this device? Drafting will need setup again.",
            isPresented: $confirmingRemove,
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                do {
                    try settings.disconnect()
                    onClose()
                } catch {
                    removeFailed = true
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func open(_ step: DiaryAISetupModel.Step) {
        setup = settings.setupModel(startingAt: step)
    }

    private func row(_ title: String, _ value: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text(title)
                Spacer()
                Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(id)
        .overlay(alignment: .bottom) { Divider() }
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
        let provider = settings.provider
        let baseURL = settings.baseURL
        let key = settings.activeKey ?? ""
        check = .checking
        Task {
            do {
                _ = try await DiaryAISetupChecker.check(provider, baseURL, key)
                check = .connected
            } catch {
                let failure = (error as? DiaryAIFailure)
                    ?? DiaryAIFailure((error as? DiaryDraftError) ?? .network(error.localizedDescription))
                check = .failed(
                    failure.error.message(providerName: settings.providerLabel, model: settings.model),
                    detail: failure.detail
                )
            }
        }
    }
}

enum DiaryAIColors {
    static let good = Color(red: 0.07, green: 0.4, blue: 0.18)
    static let bad = Color(red: 0.61, green: 0.1, blue: 0.24)
}

extension View {
    /// Sheets on the Mac need a size of their own.
    func aiSheetSize() -> some View {
        #if os(macOS)
        self.frame(minWidth: 460, minHeight: 540)
        #else
        self
        #endif
    }
}
