import Foundation
import Observation

/// What a draft is sent to.
public struct DiaryAIConnection: Equatable, Sendable {
    public var provider: DiaryAIProvider
    /// Nil for the provider's own address.
    public var baseURL: URL?
    /// Only for an OpenAI-style custom address.
    public var apiFormat: DiaryAIAPIFormat?
    public var model: String

    public init(
        provider: DiaryAIProvider, baseURL: URL? = nil, apiFormat: DiaryAIAPIFormat? = nil, model: String
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiFormat = apiFormat
        self.model = model
    }
}

/// The three steps from nothing to a first draft, as the checklist shows them.
public struct DiaryAIChecklist: Equatable, Sendable {
    public enum Step: Int, CaseIterable, Identifiable, Sendable {
        case provider = 1, model, draft
        public var id: Int { rawValue }
    }

    public enum State: Equatable, Sendable {
        case done
        /// The next thing to do.
        case next
        /// Waiting for the step before it.
        case locked
    }

    public var hasProvider: Bool
    public var hasModel: Bool
    public var hasDrafted: Bool

    public init(hasProvider: Bool, hasModel: Bool, hasDrafted: Bool) {
        self.hasProvider = hasProvider
        self.hasModel = hasProvider && hasModel
        self.hasDrafted = self.hasModel && hasDrafted
    }

    public func state(of step: Step) -> State {
        switch step {
        case .provider: hasProvider ? .done : .next
        case .model: hasModel ? .done : hasProvider ? .next : .locked
        case .draft: hasDrafted ? .done : hasModel ? .next : .locked
        }
    }

    public var isComplete: Bool { hasDrafted }

    public func title(of step: Step) -> String {
        switch step {
        case .provider: "Add a provider"
        case .model: "Select a model"
        case .draft: "Draft your first day"
        }
    }

    public func detail(of step: Step) -> String {
        switch (step, state(of: step)) {
        case (_, .done): "Done"
        case (.provider, _): "Add your own API key"
        case (.model, .locked): "Complete step 1 first"
        case (.model, _): "Choose the model that writes"
        case (.draft, .locked): "Complete step 2 first"
        case (.draft, _): "You see what is sent before it goes"
        }
    }
}

public struct DiaryAISetupDependencies: Sendable {
    /// Lists the models a key can use, or throws why it cannot.
    public var check: @Sendable (DiaryAIProvider, URL?, String) async throws -> [String]
    /// The list to use when the provider's failed (true) or was empty.
    public var fallback: @Sendable (DiaryAIProvider, URL?, Bool, [String]) async -> DiaryAIModelList
    public var quickTest: @Sendable (DiaryAIConnection, String) async throws -> DiaryAIQuickTest
    /// Writes a key to the Keychain; an empty one removes what was there.
    public var saveKey: @MainActor (DiaryAIProvider, URL?, String) throws -> Void
    public var loadKey: @MainActor (DiaryAIProvider, URL?) -> String?
    /// Makes the connection the one drafts use.
    public var commit: @MainActor (DiaryAIConnection) -> Void
    public var previousModels: @MainActor (DiaryAIProvider, URL?) -> [String]
    public var rememberModels: @MainActor (DiaryAIProvider, URL?, [String]) -> Void
    /// Whether the data-sharing notice still has to be accepted.
    public var needsNotice: @MainActor () -> Bool
    public var acceptNotice: @MainActor () -> Void
    /// How long "Key works" shows before the next step.
    public var pause: Duration

    public init(
        check: @escaping @Sendable (DiaryAIProvider, URL?, String) async throws -> [String],
        fallback: @escaping @Sendable (DiaryAIProvider, URL?, Bool, [String]) async -> DiaryAIModelList = {
            DiaryAIModelFallback.decide(
                failed: $2, isThirdParty: DiaryAIModelFallback.isThirdParty(provider: $0, baseURL: $1),
                catalog: [], builtIn: $0.suggestedModels, previous: $3
            )
        },
        quickTest: @escaping @Sendable (DiaryAIConnection, String) async throws -> DiaryAIQuickTest = { _, _ in
            DiaryAIQuickTest(result: .success(""), seconds: 0)
        },
        saveKey: @escaping @MainActor (DiaryAIProvider, URL?, String) throws -> Void,
        loadKey: @escaping @MainActor (DiaryAIProvider, URL?) -> String?,
        commit: @escaping @MainActor (DiaryAIConnection) -> Void,
        previousModels: @escaping @MainActor (DiaryAIProvider, URL?) -> [String] = { _, _ in [] },
        rememberModels: @escaping @MainActor (DiaryAIProvider, URL?, [String]) -> Void = { _, _, _ in },
        needsNotice: @escaping @MainActor () -> Bool = { false },
        acceptNotice: @escaping @MainActor () -> Void = {},
        pause: Duration = .milliseconds(500)
    ) {
        self.check = check
        self.fallback = fallback
        self.quickTest = quickTest
        self.saveKey = saveKey
        self.loadKey = loadKey
        self.commit = commit
        self.previousModels = previousModels
        self.rememberModels = rememberModels
        self.needsNotice = needsNotice
        self.acceptNotice = acceptNotice
        self.pause = pause
    }
}

/// The AI setup flow: data notice (once), provider, key, model, connected.
/// A key is saved only after the provider accepted it (or the person chose to
/// go on after a failure that is not the key's fault).
@MainActor
@Observable
public final class DiaryAISetupModel: Identifiable {
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }

    public enum Step: Int, Equatable, Sendable {
        case notice, provider, key, model, connected
    }

    public enum KeyCheck: Equatable, Sendable {
        case idle
        case checking
        case valid
        case invalid(DiaryDraftError)
        case saveFailed
    }

    public private(set) var step: Step
    public private(set) var provider: DiaryAIProvider
    public private(set) var keyCheck = KeyCheck.idle
    /// What the provider answered to the last failed check.
    public private(set) var failureDetail: String?
    public private(set) var models: [String] = []
    public private(set) var listSource = DiaryAIModelList.Source.provider
    /// Why the provider's own list is not shown.
    public private(set) var listFailure: String?
    /// The result line of the last Refresh.
    public private(set) var refreshNote: String?
    public private(set) var isLoadingModels = false
    public private(set) var connection: DiaryAIConnection?

    /// Required for a server of your own, optional where a relay may stand in.
    public var baseURLText: String {
        didSet { if baseURLText != oldValue { resetCheck() } }
    }
    public var appendsV1 = true {
        didSet { if appendsV1 != oldValue { resetCheck() } }
    }
    public var apiFormat = DiaryAIAPIFormat.chatCompletions
    public var keyText = "" {
        didSet { if keyText != oldValue { resetCheck() } }
    }
    public var searchText = ""
    public var selectedModel: String
    public var manualModelID = ""
    public private(set) var isEnteringModelID = false

    @ObservationIgnored private let dependencies: DiaryAISetupDependencies
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var stepAfterNotice: Step
    @ObservationIgnored private var hasList = false

    public init(
        dependencies: DiaryAISetupDependencies,
        provider: DiaryAIProvider = .anthropic,
        baseURLText: String = "",
        apiFormat: DiaryAIAPIFormat = .chatCompletions,
        currentModel: String = "",
        startingAt step: Step = .provider
    ) {
        self.dependencies = dependencies
        self.provider = provider
        self.baseURLText = baseURLText
        // A saved address is already complete, with or without /v1.
        self.appendsV1 = baseURLText.isEmpty
        self.apiFormat = apiFormat
        self.selectedModel = currentModel
        let needsNotice = dependencies.needsNotice()
        self.stepAfterNotice = step == .notice ? .provider : step
        self.step = needsNotice ? .notice : self.stepAfterNotice
    }

    // MARK: Notice

    public func acceptNotice() {
        guard step == .notice else { return }
        dependencies.acceptNotice()
        step = stepAfterNotice
    }

    // MARK: Provider

    public func choose(_ provider: DiaryAIProvider) {
        if provider != self.provider {
            self.provider = provider
            keyText = ""
            baseURLText = ""
            appendsV1 = true
            apiFormat = .chatCompletions
            selectedModel = ""
        }
        resetCheck()
        step = .key
    }

    public func back() {
        generation += 1
        switch step {
        case .key: step = .provider
        case .model: step = .key
        case .notice, .provider, .connected: break
        }
        keyCheck = .idle
    }

    // MARK: Key

    private var trimmedKey: String { keyText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedBase: String { baseURLText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var usesBase: Bool {
        provider.needsBaseURL || (provider.acceptsCustomBase && !trimmedBase.isEmpty)
    }

    /// The address as it will be used, nil for the provider's own or when
    /// what was typed is not an address.
    public var baseURL: URL? {
        usesBase ? DiaryAIBaseURL.parse(trimmedBase, appendingV1: appendsV1) : nil
    }

    /// Typed input that leaving now would lose.
    public var hasUnsavedKey: Bool { step == .key && !keyText.isEmpty && keyCheck != .valid }

    /// Continue is offered once there is something to check. A server of
    /// your own may need no key, but it needs an address.
    public var canContinueKey: Bool {
        guard keyCheck != .checking else { return false }
        if provider.needsBaseURL { return !trimmedBase.isEmpty }
        return !trimmedKey.isEmpty || usesBase
    }

    public var isChecking: Bool { keyCheck == .checking }

    /// Whether to offer "Continue anyway": never for a key the provider refused.
    public var canContinueAnyway: Bool {
        guard case let .invalid(error) = keyCheck else { return false }
        return error.allowsContinueAnyway
    }

    /// Checks the key, then saves it and moves on. Nothing is saved when the
    /// check fails.
    public func submitKey() async {
        guard canContinueKey else { return }
        let baseURL = baseURL
        if usesBase, baseURL == nil {
            keyCheck = .invalid(.invalidAddress)
            return
        }
        generation += 1
        let mine = generation
        keyCheck = .checking
        failureDetail = nil
        let provider = provider
        let key = trimmedKey
        let result: Result<[String], DiaryAIFailure>
        do {
            result = .success(try await dependencies.check(provider, baseURL, key))
        } catch is CancellationError {
            return
        } catch {
            result = .failure(Self.failure(error))
        }
        guard mine == generation else { return }
        switch result {
        case let .failure(failure):
            failureDetail = failure.detail
            keyCheck = .invalid(failure.error)
        case let .success(fetched):
            guard save(key, baseURL) else { return }
            keyCheck = .valid
            let list = fetched.isEmpty
                ? await dependencies.fallback(provider, baseURL, false, dependencies.previousModels(provider, baseURL))
                : DiaryAIModelList(models: fetched, source: .provider)
            try? await Task.sleep(for: dependencies.pause)
            guard mine == generation else { return }
            listFailure = fetched.isEmpty ? "the provider listed no models" : nil
            enterModelStep(list)
        }
    }

    /// For a quota or connection failure: keep the key and pick from a
    /// fallback list. An invalid key never gets here.
    @discardableResult
    public func continueAnyway() async -> Bool {
        guard case let .invalid(error) = keyCheck, canContinueAnyway else { return false }
        let baseURL = baseURL
        let provider = provider
        guard save(trimmedKey, baseURL) else { return false }
        generation += 1
        let mine = generation
        keyCheck = .checking
        let list = await dependencies.fallback(provider, baseURL, true, dependencies.previousModels(provider, baseURL))
        guard mine == generation else { return false }
        listFailure = error.message(providerName: provider.shortName)
        enterModelStep(list)
        return true
    }

    private static func failure(_ error: any Error) -> DiaryAIFailure {
        (error as? DiaryAIFailure)
            ?? (error as? DiaryDraftError).map { DiaryAIFailure($0) }
            ?? DiaryAIFailure(.network(error.localizedDescription))
    }

    private func save(_ key: String, _ baseURL: URL?) -> Bool {
        // A server of your own with no key has nothing to store.
        do {
            try dependencies.saveKey(provider, baseURL, key)
            return true
        } catch {
            keyCheck = .saveFailed
            return false
        }
    }

    private func resetCheck() {
        generation += 1
        hasList = false
        failureDetail = nil
        if keyCheck != .idle { keyCheck = .idle }
    }

    // MARK: Model

    private func enterModelStep(_ list: DiaryAIModelList) {
        apply(list)
        refreshNote = nil
        searchText = ""
        step = .model
    }

    private func apply(_ list: DiaryAIModelList) {
        hasList = true
        models = list.models
        listSource = list.source
        if list.source == .provider { dependencies.rememberModels(provider, baseURL, list.models) }
        isEnteringModelID = models.isEmpty
        let listing = DiaryAIModelCatalog.listing(provider: provider, fetched: models)
        if !selectedModel.isEmpty, models.contains(selectedModel) { return }
        selectedModel = listing.defaultModel ?? ""
    }

    /// The list with the stored key: the provider's, or a fallback and why.
    private func fetchList() async -> (list: DiaryAIModelList, failure: DiaryAIFailure?) {
        let provider = provider
        let baseURL = baseURL
        let key = dependencies.loadKey(provider, baseURL) ?? ""
        let previous = models.isEmpty ? dependencies.previousModels(provider, baseURL) : models
        do {
            let fetched = try await dependencies.check(provider, baseURL, key)
            if !fetched.isEmpty { return (DiaryAIModelList(models: fetched, source: .provider), nil) }
            return (await dependencies.fallback(provider, baseURL, false, previous), nil)
        } catch {
            return (await dependencies.fallback(provider, baseURL, true, previous), Self.failure(error))
        }
    }

    /// Fills the model step when it was opened on its own, to change the model.
    public func loadModels() async {
        guard step == .model, !hasList else { return }
        isLoadingModels = true
        generation += 1
        let mine = generation
        let (list, failure) = await fetchList()
        guard mine == generation else { return }
        listFailure = failure.map { $0.detail ?? $0.error.message(providerName: provider.shortName) }
            ?? (list.source == .provider ? nil : "the provider listed no models")
        apply(list)
        isLoadingModels = false
    }

    /// Asks again, keeping the choice, and says what changed.
    public func refresh() async {
        guard step == .model, !isLoadingModels else { return }
        isLoadingModels = true
        generation += 1
        let mine = generation
        let before = Set(models)
        let (list, failure) = await fetchList()
        guard mine == generation else { return }
        let reason = failure.map { $0.detail ?? $0.error.message(providerName: provider.shortName) }
        listFailure = list.source == .provider ? nil : reason ?? "the provider listed no models"
        let why = reason ?? "empty list"
        switch list.source {
        case .provider:
            let after = Set(list.models)
            refreshNote = "Found \(after.count) models (\(after.subtracting(before).count) new, \(before.subtracting(after).count) removed)."
        case .publicCatalog:
            refreshNote = "The provider's list was unavailable (\(why)). Showing \(list.models.count) from the public catalog."
        case .builtIn:
            refreshNote = "The provider's list was unavailable (\(why)). Showing the built-in list."
        case .kept:
            refreshNote = "Couldn't refresh (\(why)). The current list was kept."
        }
        apply(list)
        isLoadingModels = false
    }

    /// One tiny real request to a model, with the stored key.
    public func quickTest(_ model: String) async throws -> DiaryAIQuickTest {
        let baseURL = baseURL
        return try await dependencies.quickTest(
            DiaryAIConnection(provider: provider, baseURL: baseURL, apiFormat: format(baseURL), model: model),
            dependencies.loadKey(provider, baseURL) ?? ""
        )
    }

    private func format(_ baseURL: URL?) -> DiaryAIAPIFormat? {
        baseURL != nil && provider != .anthropic ? apiFormat : nil
    }

    public var listing: DiaryAIModelCatalog.Listing {
        DiaryAIModelCatalog.listing(provider: provider, fetched: models, query: searchText)
    }

    public func enterModelID() { isEnteringModelID = true }

    public func chooseListedModel(_ id: String) {
        selectedModel = id
        isEnteringModelID = false
    }

    public var chosenModel: String {
        isEnteringModelID ? manualModelID.trimmingCharacters(in: .whitespacesAndNewlines) : selectedModel
    }

    public var canFinishModel: Bool { !chosenModel.isEmpty && !isLoadingModels }

    public func confirmModel() {
        guard canFinishModel else { return }
        let baseURL = baseURL
        let connection = DiaryAIConnection(
            provider: provider, baseURL: baseURL, apiFormat: format(baseURL), model: chosenModel
        )
        dependencies.commit(connection)
        self.connection = connection
        step = .connected
    }
}
