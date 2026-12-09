import Foundation
import LocalJournalCore
import Observation
import SwiftUI

enum TripAIPurpose: String, CaseIterable {
    case importGuide, plan, ask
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
    /// The fallback order the bridge asks in, after the default provider.
    private(set) var order: [DiaryAIProvider] {
        didSet { defaults.set(order.map(\.rawValue), forKey: DiaryAIBridgeConfig.orderKey) }
    }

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
        order = DiaryAIBridgeConfig.ordered(defaults.stringArray(forKey: DiaryAIBridgeConfig.orderKey) ?? [])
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
        // Existing settings move onto the OpenMinis bridge here, at launch.
        syncBridge()
    }

    /// Mirrors the providers into the OpenMinis bridge config, which drafts
    /// and Trips read their fallback order from. Keys stay in the Keychain.
    private func syncBridge() {
        let saved = DiaryAIBridgeConfig.savedConnections { [defaults] in defaults.object(forKey: $0) }
        try? DiaryAIBridgeConfig.sync(active: provider, connections: saved.connections, keys: keys)
    }

    /// Providers to fall back on, in the bridge's group order, after the
    /// active one. Only providers the person agreed to send this to are
    /// asked: drafts when `purpose` is nil, otherwise that Trips purpose.
    func fallbackRoutes(for purpose: TripAIPurpose? = nil) -> [DiaryAIRoute] {
        DiaryAIBridgeConfig.routes(keys: keys) { [self] candidate in
            guard candidate != provider else { return false }
            if let purpose { return tripConsents.contains(Self.tripConsentKey(candidate, purpose)) }
            return consentedProviders.contains(candidate)
        }
    }

    var baseURL: URL? { baseURL(for: provider) }
    var address: String { address(for: provider) }
    var apiFormat: DiaryAIAPIFormat? { apiFormat(for: provider) }
    private var scope: String? { scope(for: provider) }

    func baseURL(for provider: DiaryAIProvider) -> URL? {
        guard provider.needsBaseURL || provider.acceptsCustomBase else { return nil }
        return DiaryAIBaseURL.parse(address(for: provider))
    }

    func address(for provider: DiaryAIProvider) -> String { addresses[provider] ?? "" }

    func apiFormat(for provider: DiaryAIProvider) -> DiaryAIAPIFormat? {
        baseURL(for: provider) != nil && provider != .anthropic ? formats[provider] ?? .chatCompletions : nil
    }

    private func scope(for provider: DiaryAIProvider) -> String? {
        DiaryAIKeyStore.scope(provider: provider, baseURL: baseURL(for: provider))
    }

    private func storedKey(for provider: DiaryAIProvider) -> String? {
        keys.key(for: provider, scope: scope(for: provider))
    }

    /// Finished providers, as the bridge asks them: the default first, then
    /// the fallback order. Reads `hasKey` so views follow key changes.
    var connectedProviders: [DiaryAIProvider] {
        _ = hasKey
        let finished = order.filter { candidate in
            guard !pendingProviders.contains(candidate) else { return false }
            if candidate.needsBaseURL { return baseURL(for: candidate) != nil }
            return storedKey(for: candidate) != nil || scope(for: candidate) != nil
        }
        return finished.filter { $0 == provider } + finished.filter { $0 != provider }
    }

    func model(for provider: DiaryAIProvider) -> String {
        let stored = models[provider]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return stored.isEmpty ? provider.defaultModel : stored
    }

    func maskedKey(for provider: DiaryAIProvider) -> String {
        guard let key = storedKey(for: provider) else { return "None" }
        guard key.count >= 16 else { return "••••" }
        return "\(key.prefix(6))••••\(key.suffix(4))"
    }

    func label(for provider: DiaryAIProvider) -> String {
        provider.needsBaseURL || scope(for: provider) != nil
            ? (baseURL(for: provider)?.host() ?? provider.shortName) : provider.displayName
    }

    /// The key to send to `provider`. An address of your own may need none.
    func key(for provider: DiaryAIProvider) -> String? {
        storedKey(for: provider) ?? (provider.needsBaseURL || scope(for: provider) != nil ? "" : nil)
    }

    /// The default provider is asked first; the others follow in this order.
    /// Putting another provider first makes it the default.
    func reorder(_ providers: [DiaryAIProvider]) {
        order = DiaryAIBridgeConfig.ordered(providers.map(\.rawValue) + order.map(\.rawValue))
        if let first = providers.first, first != provider {
            provider = first
            refreshKeyState()
        }
        syncBridge()
    }

    func makeDefault(_ provider: DiaryAIProvider) {
        reorder([provider] + connectedProviders.filter { $0 != provider })
    }

    /// The models a provider listed when it was last asked, for the picker.
    func knownModels(for provider: DiaryAIProvider) -> [String] {
        defaults.stringArray(forKey: Self.listKey(provider, baseURL(for: provider))) ?? provider.suggestedModels
    }

    /// Asks the provider for its models again; the old list stays on failure.
    func refreshModels(for provider: DiaryAIProvider) async {
        let baseURL = baseURL(for: provider)
        guard let key = key(for: provider),
              let models = try? await DiaryAISetupChecker.check(provider, baseURL, key), !models.isEmpty
        else { return }
        defaults.set(models, forKey: Self.listKey(provider, baseURL))
    }

    /// The model drafts use: picked here, it is this provider's model and the
    /// provider becomes the default.
    func choose(_ model: String, for provider: DiaryAIProvider) {
        models[provider] = model
        store(model, "model", provider)
        makeDefault(provider)
    }

    func connection(_ provider: DiaryAIProvider, model: String) -> DiaryAIConnection? {
        guard connectedProviders.contains(provider) else { return nil }
        return DiaryAIConnection(
            provider: provider, baseURL: baseURL(for: provider), apiFormat: apiFormat(for: provider), model: model
        )
    }

    /// Whether `provider` may be sent this kind of request: drafts when
    /// `purpose` is nil, otherwise that Trips purpose.
    func hasConsented(_ provider: DiaryAIProvider, to purpose: TripAIPurpose?) -> Bool {
        if let purpose { return tripConsents.contains(Self.tripConsentKey(provider, purpose)) }
        return consentedProviders.contains(provider)
    }

    /// Given or taken back from the provider's page, after the person has
    /// read what is sent.
    func setConsent(_ allowed: Bool, _ provider: DiaryAIProvider, to purpose: TripAIPurpose?) {
        let key = purpose.map { Self.tripConsentKey(provider, $0) } ?? Self.consentKey(provider)
        if allowed {
            if let purpose { tripConsents.insert(Self.tripConsentKey(provider, purpose)) } else { consentedProviders.insert(provider) }
            defaults.set(true, forKey: key)
        } else {
            if let purpose { tripConsents.remove(Self.tripConsentKey(provider, purpose)) } else { consentedProviders.remove(provider) }
            defaults.removeObject(forKey: key)
        }
    }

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
    var activeKey: String? { key(for: provider) }

    /// "sk-ant-••••6f2a": enough to tell two keys apart.
    var maskedKey: String { maskedKey(for: provider) }

    /// "Anthropic · claude-sonnet-5-5", or nil before setup.
    var summary: String? {
        isEnabled ? "\(provider.displayName) · \(model)" : nil
    }

    /// What the provider is called in a sentence.
    var providerLabel: String { label(for: provider) }

    var model: String { model(for: provider) }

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
        // A working connection stays as it is until the new one is finished:
        // a new provider waits for its model. With nothing working yet, the
        // checklist shows this provider as added.
        if !isEnabled || !connectedProviders.contains(provider) {
            if !isEnabled { self.provider = provider }
            store(baseURL?.absoluteString, "address", provider)
            addresses[provider] = baseURL?.absoluteString
            pendingProviders.insert(provider)
            defaults.set(true, forKey: Self.key("pending", provider))
        }
        refreshKeyState()
        syncBridge()
    }

    /// Finishes a provider's setup. It becomes the one drafts use when nothing
    /// else works yet; otherwise it joins the end of the fallback order.
    private func connect(_ connection: DiaryAIConnection) {
        let provider = connection.provider
        let wasConnected = connectedProviders.contains(provider)
        if !isEnabled || provider == self.provider {
            self.provider = provider
        } else if !wasConnected {
            order = order.filter { $0 != provider }.inserting(provider, after: connectedProviders.last)
        }
        addresses[provider] = connection.baseURL?.absoluteString
        store(connection.baseURL?.absoluteString, "address", provider)
        formats[provider] = connection.apiFormat
        store(connection.apiFormat?.rawValue, "format", provider)
        models[provider] = connection.model
        store(connection.model, "model", provider)
        pendingProviders.remove(provider)
        defaults.removeObject(forKey: Self.key("pending", provider))
        refreshKeyState()
        syncBridge()
    }

    /// Removes the key and forgets what was agreed for this provider. With no
    /// key left anywhere, the data notice is asked again.
    func disconnect() throws { try disconnect(provider) }

    /// The next provider in the order takes over when the default goes.
    func disconnect(_ provider: DiaryAIProvider) throws {
        let next = connectedProviders.first { $0 != provider }
        try keys.removeKey(for: provider, scope: scope(for: provider))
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
        if provider == self.provider, let next { self.provider = next }
        refreshKeyState()
        if DiaryAIProvider.allCases.allSatisfy({ keys.key(for: $0) == nil }) {
            noticeAccepted = false
            hasDrafted = false
        }
        syncBridge()
    }

    private func refreshKeyState() {
        hasKey = keys.key(for: provider, scope: scope) != nil
    }

    /// The setup flow wired to the real provider and the Keychain.
    func setupModel(
        for provider: DiaryAIProvider? = nil, startingAt step: DiaryAISetupModel.Step = .provider,
        importing share: DiaryAIProviderShare? = nil
    ) -> DiaryAISetupModel {
        let provider = share?.provider ?? provider ?? self.provider
        let current = connectedProviders.contains(provider) && (provider != self.provider || isEnabled)
        return DiaryAISetupModel(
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
            baseURLText: share?.baseURL ?? address(for: provider),
            apiFormat: share?.apiFormat ?? formats[provider] ?? .chatCompletions,
            currentModel: share?.model ?? (current ? model(for: provider) : ""),
            startingAt: step
        )
    }

    /// This provider's setup as a file to share: address, format and models,
    /// never its key.
    func share(_ provider: DiaryAIProvider) -> DiaryAIProviderShare {
        DiaryAIProviderShare(
            provider: provider, label: label(for: provider),
            baseURL: baseURL(for: provider)?.absoluteString, apiFormat: apiFormat(for: provider),
            model: model(for: provider), models: knownModels(for: provider)
        )
    }

    /// Opens the setup flow filled from a shared file; the key is the
    /// importer's own. The file's model list is kept for the picker when
    /// this device has none for that address yet.
    func setupModel(importing share: DiaryAIProviderShare) -> DiaryAISetupModel {
        let listKey = Self.listKey(share.provider, DiaryAIBaseURL.parse(share.baseURL ?? ""))
        if defaults.stringArray(forKey: listKey) == nil, !share.models.isEmpty {
            defaults.set(share.models, forKey: listKey)
        }
        return setupModel(for: share.provider, startingAt: .provider, importing: share)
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
    #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
    @State private var showsChatGPT = false
    #endif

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
                        Text(settings.isEnabled
                            ? (settings.connectedProviders.count > 1 ? "Connected · \(settings.connectedProviders.count) providers" : "Connected")
                            : "Your own key, billed by your provider")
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
            #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
            Button("ChatGPT Plan") { showsChatGPT = true }
                .accessibilityIdentifier("settings-chatgpt-plan")
            #endif
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("me-row-ai")
        .sheet(item: $setup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in setup = nil }
                .aiSheetSize()
        }
        #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
        .sheet(isPresented: $showsChatGPT) {
            DiaryChatGPTPlanView { showsChatGPT = false }
        }
        #endif
        .sheet(isPresented: $managing) {
            DiaryAIProvidersView { managing = false }
                .aiSheetSize()
        }
    }
}

private extension Array where Element: Equatable {
    /// `element` right after `anchor`, or at the end without one.
    func inserting(_ element: Element, after anchor: Element?) -> [Element] {
        var copy = self
        if let anchor, let index = copy.firstIndex(of: anchor) {
            copy.insert(element, at: index + 1)
        } else {
            copy.append(element)
        }
        return copy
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
