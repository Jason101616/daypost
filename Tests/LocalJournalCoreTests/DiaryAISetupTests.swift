import Foundation
import XCTest
@testable import LocalJournalCore

/// The AI setup flow, the model list and the error copy. No network and no
/// Keychain: the provider and the key store are scripts.
@MainActor
final class DiaryAISetupTests: XCTestCase {
    /// Records what the flow did, and answers the key check from a script.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var _checks: [(DiaryAIProvider, URL?, String)] = []
        private var _saved: [(DiaryAIProvider, String)] = []
        var answer: @Sendable () async throws -> [String] = { [] }
        var saveError: Error?
        var acceptedNotice = false
        var committed: [DiaryAIConnection] = []
        var stored: [DiaryAIProvider: String] = [:]

        var checks: [(DiaryAIProvider, URL?, String)] { lock.withLock { _checks } }
        var saved: [(DiaryAIProvider, String)] { lock.withLock { _saved } }
        func recordCheck(_ provider: DiaryAIProvider, _ url: URL?, _ key: String) {
            lock.withLock { _checks.append((provider, url, key)) }
        }
        func recordSave(_ provider: DiaryAIProvider, _ key: String) {
            lock.withLock { _saved.append((provider, key)) }
        }
    }

    private func model(
        _ script: Script, provider: DiaryAIProvider = .anthropic, address: String = "",
        current: String = "", step: DiaryAISetupModel.Step = .provider, needsNotice: Bool = false
    ) -> DiaryAISetupModel {
        DiaryAISetupModel(
            dependencies: DiaryAISetupDependencies(
                check: { provider, url, key in
                    script.recordCheck(provider, url, key)
                    return try await script.answer()
                },
                saveKey: { provider, _, key in
                    if let error = script.saveError { throw error }
                    script.recordSave(provider, key)
                },
                loadKey: { provider, _ in script.stored[provider] },
                commit: { script.committed.append($0) },
                needsNotice: { needsNotice && !script.acceptedNotice },
                acceptNotice: { script.acceptedNotice = true },
                pause: .zero
            ),
            provider: provider, baseURLText: address, currentModel: current, startingAt: step
        )
    }

    private let anthropicList = [
        "claude-3-7-sonnet", "claude-haiku-5-5", "claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5",
    ]

    // MARK: The happy path

    func testProviderKeyModelConnectedSavesTheKeyOnlyAfterItWorked() async {
        let script = Script()
        script.answer = { [anthropicList] in anthropicList }
        let flow = model(script)
        XCTAssertEqual(flow.step, .provider)
        flow.choose(.anthropic)
        XCTAssertEqual(flow.step, .key)
        XCTAssertFalse(flow.canContinueKey)
        flow.keyText = "  sk-ant-test \n"
        XCTAssertTrue(flow.canContinueKey)
        await flow.submitKey()

        XCTAssertEqual(script.checks.count, 1)
        XCTAssertEqual(script.checks.first?.2, "sk-ant-test")
        XCTAssertEqual(script.saved.map(\.1), ["sk-ant-test"])
        XCTAssertEqual(flow.step, .model)
        XCTAssertEqual(flow.listSource, .provider)
        // The first recommended model that the key can see is already chosen.
        XCTAssertEqual(flow.selectedModel, "claude-sonnet-5-5")
        XCTAssertTrue(flow.canFinishModel)
        XCTAssertTrue(script.committed.isEmpty, "nothing is connected until the model is confirmed")

        flow.confirmModel()
        XCTAssertEqual(flow.step, .connected)
        XCTAssertEqual(script.committed, [DiaryAIConnection(provider: .anthropic, model: "claude-sonnet-5-5")])
        XCTAssertEqual(flow.connection, script.committed.first)
    }

    func testBackStepsOneAtATimeAndKeepsWhatWasTyped() async {
        let script = Script()
        script.answer = { ["gpt-6.2-astra"] }
        let flow = model(script)
        flow.choose(.openAI)
        flow.keyText = "k"
        await flow.submitKey()
        XCTAssertEqual(flow.step, .model)
        flow.back()
        XCTAssertEqual(flow.step, .key)
        XCTAssertEqual(flow.keyText, "k")
        XCTAssertEqual(flow.keyCheck, .idle)
        flow.back()
        XCTAssertEqual(flow.step, .provider)
        flow.back()
        XCTAssertEqual(flow.step, .provider)
        // Choosing another provider starts clean.
        flow.choose(.gemini)
        XCTAssertEqual(flow.keyText, "")
        XCTAssertEqual(flow.provider, .gemini)
    }

    // MARK: Failures

    func testAnInvalidKeyIsNeverSavedAndNeverOffersToContinue() async {
        let script = Script()
        script.answer = { throw DiaryDraftError.invalidKey }
        let flow = model(script)
        flow.choose(.anthropic)
        flow.keyText = "wrong"
        await flow.submitKey()
        XCTAssertEqual(flow.keyCheck, .invalid(.invalidKey))
        XCTAssertEqual(flow.step, .key)
        XCTAssertTrue(script.saved.isEmpty)
        XCTAssertFalse(flow.canContinueAnyway)
        let refused = await flow.continueAnyway()
        XCTAssertFalse(refused)
        XCTAssertEqual(flow.step, .key)
        XCTAssertTrue(script.saved.isEmpty)
        // Editing the key clears the failure.
        flow.keyText = "wrong2"
        XCTAssertEqual(flow.keyCheck, .idle)
    }

    func testQuotaAndConnectionFailuresMayContinueWithTheBuiltInList() async {
        for failure in [DiaryDraftError.quotaExhausted, .network("offline")] {
            let script = Script()
            script.answer = { throw failure }
            let flow = model(script)
            flow.choose(.anthropic)
            flow.keyText = "sk-test"
            await flow.submitKey()
            XCTAssertEqual(flow.keyCheck, .invalid(failure))
            XCTAssertTrue(script.saved.isEmpty, "a failed check saves nothing")
            XCTAssertTrue(flow.canContinueAnyway)

            let continued = await flow.continueAnyway()
            XCTAssertTrue(continued)
            XCTAssertEqual(script.saved.map(\.1), ["sk-test"])
            XCTAssertEqual(flow.step, .model)
            XCTAssertEqual(flow.listSource, .builtIn)
            XCTAssertEqual(flow.models, DiaryAIProvider.anthropic.suggestedModels)
            XCTAssertEqual(flow.selectedModel, "claude-sonnet-5-5")
        }
    }

    func testOtherFailuresOnlyOfferToTryAgain() async {
        let failures: [DiaryDraftError] = [
            .invalidKey, .invalidKeyFormat, .rateLimited, .providerUnavailable, .rejected("x"), .modelUnavailable,
        ]
        for failure in failures {
            let script = Script()
            script.answer = { throw failure }
            let flow = model(script)
            flow.choose(.openAI)
            flow.keyText = "sk-test"
            await flow.submitKey()
            XCTAssertFalse(flow.canContinueAnyway, "\(failure)")
        }
        // A failure that is not a DiaryDraftError reads as a connection problem.
        struct Odd: Error {}
        let script = Script()
        script.answer = { throw Odd() }
        let flow = model(script)
        flow.choose(.openAI)
        flow.keyText = "sk-test"
        await flow.submitKey()
        guard case .invalid(.network) = flow.keyCheck else { return XCTFail("\(flow.keyCheck)") }
        XCTAssertTrue(flow.canContinueAnyway)
    }

    func testAKeychainFailureIsReportedAndDoesNotAdvance() async {
        let script = Script()
        script.answer = { ["claude-sonnet-5-5"] }
        script.saveError = DiaryAIKeyStoreError.keychain(-25299)
        let flow = model(script)
        flow.choose(.anthropic)
        flow.keyText = "sk-test"
        await flow.submitKey()
        XCTAssertEqual(flow.keyCheck, .saveFailed)
        XCTAssertEqual(flow.step, .key)
        XCTAssertTrue(flow.canContinueKey, "it can be tried again")
        let continued = await flow.continueAnyway()
        XCTAssertFalse(continued)
    }

    func testBackWhileCheckingDropsTheLateAnswer() async {
        let script = Script()
        let gate = AsyncGate()
        script.answer = {
            await gate.wait()
            return ["claude-sonnet-5-5"]
        }
        let flow = model(script)
        flow.choose(.anthropic)
        flow.keyText = "sk-test"
        let pending = Task { await flow.submitKey() }
        while !flow.isChecking { await Task.yield() }
        XCTAssertFalse(flow.canContinueKey, "a second tap is ignored while checking")
        flow.back()
        XCTAssertEqual(flow.step, .provider)
        await gate.open()
        await pending.value
        XCTAssertEqual(flow.step, .provider)
        XCTAssertEqual(flow.keyCheck, .idle)
        XCTAssertTrue(script.saved.isEmpty, "an answer nobody waited for saves nothing")
    }

    // MARK: Servers of your own

    func testOtherProviderNeedsAnAddressAndMayHaveNoKey() async {
        let script = Script()
        script.answer = { [] }
        let flow = model(script)
        flow.choose(.custom)
        XCTAssertFalse(flow.canContinueKey)
        flow.baseURLText = "not an address"
        XCTAssertTrue(flow.canContinueKey)
        await flow.submitKey()
        XCTAssertEqual(flow.keyCheck, .invalid(.invalidAddress))
        XCTAssertTrue(script.checks.isEmpty, "a bad address is refused before any request")

        flow.baseURLText = "http://localhost:11434/v1/"
        await flow.submitKey()
        XCTAssertEqual(script.checks.first?.1?.absoluteString, "http://localhost:11434/v1")
        XCTAssertEqual(script.checks.first?.2, "")
        XCTAssertEqual(script.saved.map(\.1), [""], "no key: anything stored for this address is removed")
        // The server listed nothing, so the model is typed.
        XCTAssertEqual(flow.step, .model)
        XCTAssertTrue(flow.isEnteringModelID)
        XCTAssertFalse(flow.canFinishModel)
        flow.manualModelID = "  llama3.2 "
        XCTAssertTrue(flow.canFinishModel)
        flow.confirmModel()
        XCTAssertEqual(
            script.committed,
            [DiaryAIConnection(
                provider: .custom, baseURL: URL(string: "http://localhost:11434/v1"),
                apiFormat: .chatCompletions, model: "llama3.2"
            )]
        )
    }

    // MARK: Models

    func testListingPutsRecommendedFirstDropsNonChatModelsAndSearches() {
        let fetched = ["text-embedding-3-large", "gpt-5-mini", "gpt-6.2-astra", "whisper-1", "gpt-6.2-sol", "gpt-5-mini"]
        let listing = DiaryAIModelCatalog.listing(provider: .openAI, fetched: fetched)
        XCTAssertEqual(listing.recommended, ["gpt-6.2-sol", "gpt-6.2-astra"])
        XCTAssertEqual(listing.others, ["gpt-5-mini"])
        XCTAssertEqual(listing.defaultModel, "gpt-6.2-sol")
        XCTAssertEqual(listing.matching, 1)

        let found = DiaryAIModelCatalog.listing(provider: .openAI, fetched: fetched, query: " ASTRA ")
        XCTAssertEqual(found.recommended, ["gpt-6.2-astra"])
        XCTAssertEqual(found.others, [])
        XCTAssertEqual(found.matching, 0)
        XCTAssertEqual(DiaryAIModelCatalog.listing(provider: .openAI, fetched: fetched, query: "zzz").recommended, [])

        // Nothing recommended is visible: no default, so the person picks.
        let none = DiaryAIModelCatalog.listing(provider: .custom, fetched: ["b-model", "a-model"])
        XCTAssertNil(none.defaultModel)
        XCTAssertEqual(none.others, ["b-model", "a-model"])
        // Anthropic and Gemini ids are not filtered by name.
        XCTAssertEqual(
            DiaryAIModelCatalog.listing(provider: .gemini, fetched: ["gemini-2.5-flash-image"]).others,
            ["gemini-2.5-flash-image"]
        )
    }

    func testModelStepSearchPickAndEnterAnId() async {
        let script = Script()
        script.answer = { [anthropicList] in anthropicList }
        let flow = model(script)
        flow.choose(.anthropic)
        flow.keyText = "sk-test"
        await flow.submitKey()
        flow.searchText = "haiku"
        XCTAssertEqual(flow.listing.recommended, ["claude-haiku-5-5"])
        XCTAssertEqual(flow.listing.others, [])
        flow.chooseListedModel("claude-haiku-5-5")
        XCTAssertEqual(flow.chosenModel, "claude-haiku-5-5")
        flow.enterModelID()
        XCTAssertEqual(flow.chosenModel, "")
        XCTAssertFalse(flow.canFinishModel)
        flow.manualModelID = "claude-future"
        flow.confirmModel()
        XCTAssertEqual(script.committed.first?.model, "claude-future")
    }

    func testChangingTheModelLoadsTheListWithTheSavedKeyOrFallsBack() async {
        let script = Script()
        script.stored[.anthropic] = "sk-saved"
        script.answer = { ["claude-opus-5-5", "claude-sonnet-5-5"] }
        let flow = model(script, current: "claude-opus-5-5", step: .model)
        await flow.loadModels()
        XCTAssertEqual(script.checks.first?.2, "sk-saved")
        XCTAssertEqual(flow.selectedModel, "claude-opus-5-5", "the current model stays chosen")
        XCTAssertFalse(flow.isLoadingModels)

        let down = Script()
        down.answer = { throw DiaryDraftError.network("offline") }
        let offline = model(down, step: .model)
        await offline.loadModels()
        XCTAssertEqual(offline.listSource, .builtIn)
        XCTAssertEqual(offline.selectedModel, "claude-sonnet-5-5")

        // Only the model step loads a list.
        let other = model(Script())
        await other.loadModels()
        XCTAssertTrue(other.models.isEmpty)
    }

    func testConfirmNeedsAModel() {
        let flow = model(Script(), step: .model)
        flow.confirmModel()
        XCTAssertEqual(flow.step, .model)
        XCTAssertNil(flow.connection)
    }

    // MARK: Notice, custom base, refresh

    func testTheDataNoticeComesFirstAndOnlyOnce() {
        let script = Script()
        let first = model(script, step: .key, needsNotice: true)
        XCTAssertEqual(first.step, .notice)
        first.choose(.openAI)
        XCTAssertEqual(script.acceptedNotice, false)
        let flow = model(script, step: .key, needsNotice: true)
        flow.acceptNotice()
        XCTAssertTrue(script.acceptedNotice)
        XCTAssertEqual(flow.step, .key, "then on to where setup was headed")
        XCTAssertEqual(model(script, needsNotice: true).step, .provider)
    }

    func testARelayAddressIsOptionalGetsV1AndMayNeedNoKey() async {
        let script = Script()
        script.answer = { ["claude-sonnet-5-5"] }
        let flow = model(script)
        flow.choose(.anthropic)
        XCTAssertFalse(flow.canContinueKey)
        flow.baseURLText = "relay.example.com/api"
        XCTAssertTrue(flow.canContinueKey)
        XCTAssertEqual(flow.baseURL?.absoluteString, "https://relay.example.com/api/v1")
        flow.appendsV1 = false
        XCTAssertEqual(flow.baseURL?.absoluteString, "https://relay.example.com/api")
        flow.appendsV1 = true
        flow.keyText = "relay-key"
        XCTAssertTrue(flow.hasUnsavedKey)
        await flow.submitKey()
        XCTAssertFalse(flow.hasUnsavedKey)
        flow.confirmModel()
        XCTAssertEqual(script.committed.first?.baseURL?.absoluteString, "https://relay.example.com/api/v1")
        XCTAssertNil(script.committed.first?.apiFormat, "Anthropic has one protocol")
    }

    func testASavedAddressIsNotGivenAnotherPath() {
        let flow = model(Script(), provider: .custom, address: "https://relay.example.com/api", step: .model)
        XCTAssertEqual(flow.baseURL?.absoluteString, "https://relay.example.com/api")
    }

    func testRefreshSaysWhatChangedAndKeepsTheChoice() async {
        let script = Script()
        script.answer = { ["claude-sonnet-5-5", "claude-opus-5-5"] }
        let flow = model(script, current: "claude-opus-5-5", step: .model)
        await flow.loadModels()
        script.answer = { ["claude-opus-5-5", "claude-new", "claude-newer"] }
        await flow.refresh()
        XCTAssertEqual(flow.refreshNote, "Found 3 models (2 new, 1 removed).")
        XCTAssertEqual(flow.selectedModel, "claude-opus-5-5")
        script.answer = { throw DiaryAIFailure(.providerUnavailable, detail: "HTTP 503: busy") }
        await flow.refresh()
        XCTAssertEqual(flow.listSource, .builtIn)
        XCTAssertEqual(flow.refreshNote, "The provider's list was unavailable (HTTP 503: busy). Showing the built-in list.")
    }

    func testChecklistUnlocksOneStepAtATime() {
        let start = DiaryAIChecklist(hasProvider: false, hasModel: true, hasDrafted: true)
        XCTAssertEqual(DiaryAIChecklist.Step.allCases.map(start.state), [.next, .locked, .locked])
        XCTAssertEqual(start.detail(of: .model), "Complete step 1 first")
        let added = DiaryAIChecklist(hasProvider: true, hasModel: false, hasDrafted: false)
        XCTAssertEqual(DiaryAIChecklist.Step.allCases.map(added.state), [.done, .next, .locked])
        XCTAssertEqual(added.detail(of: .draft), "Complete step 2 first")
        XCTAssertFalse(added.isComplete)
        XCTAssertTrue(DiaryAIChecklist(hasProvider: true, hasModel: true, hasDrafted: true).isComplete)
    }

    func testSearchRanksExactThenPrefixThenInsideAndCapsALongList() {
        let ids = ["x-sonnet", "sonnet", "sonnet-mini", "claude-sonnet", "s-o-n-n-e-t", "unrelated"]
        XCTAssertEqual(
            ids.compactMap { id in DiaryAIModelSearch.score(id, query: "sonnet").map { (id, $0) } }
                .sorted { $0.1 < $1.1 }.map(\.1),
            [0, 1, 2, 2, 4]
        )
        XCTAssertNil(DiaryAIModelSearch.score("unrelated", query: "sonnet"))
        let many = (0..<200).map { "model-\($0)" }
        let listing = DiaryAIModelCatalog.listing(provider: .custom, fetched: many)
        XCTAssertEqual(listing.others.count, 150)
        XCTAssertEqual(listing.matching, 200)
        XCTAssertTrue(listing.isCut)
    }

    func testListFallbackOrder() {
        func decide(_ failed: Bool, _ third: Bool, _ catalog: [String], _ builtIn: [String]) -> DiaryAIModelList {
            DiaryAIModelFallback.decide(
                failed: failed, isThirdParty: third, catalog: catalog, builtIn: builtIn, previous: ["old"]
            )
        }
        XCTAssertEqual(decide(true, true, ["c"], ["b"]), .init(models: ["old"], source: .kept))
        XCTAssertEqual(decide(true, false, ["c"], ["b"]), .init(models: ["c"], source: .publicCatalog))
        XCTAssertEqual(decide(false, true, ["c"], ["b"]), .init(models: ["c"], source: .publicCatalog))
        XCTAssertEqual(decide(true, false, [], ["b"]), .init(models: ["b"], source: .builtIn))
        XCTAssertEqual(decide(false, true, [], ["b"]), .init(models: ["old"], source: .kept))
    }

    func testVendorSignInsStayOffWithoutAVendorIssuedClientID() {
        for vendor in DiaryAIVendorSignIn.allCases {
            XCTAssertNil(vendor.configuration(in: [:]))
            XCTAssertNil(vendor.configuration(in: [vendor.configurationKey: "NO||"]))
            XCTAssertNil(vendor.configuration(in: [vendor.configurationKey: "NO|abc|x"]))
            XCTAssertNil(vendor.configuration(in: [vendor.configurationKey: "YES||x"]))
        }
        // A client ID alone is not enough: the vendor's own https addresses
        // come from the build too, since none are built in.
        XCTAssertNil(DiaryAIVendorSignIn.claude.configuration(in: ["AIVendorSignIn_claude": "YES|ours|daypost://done"]))
        XCTAssertNil(DiaryAIVendorSignIn.claude.configuration(
            in: ["AIVendorSignIn_claude": "YES|ours|daypost://done|http://a.example/auth|https://a.example/token|s"]
        ))
        let browser = DiaryAIVendorSignIn.claude.configuration(
            in: ["AIVendorSignIn_claude": "YES|ours|daypost://done|https://a.example/auth|https://a.example/token|read write"]
        )
        XCTAssertEqual(browser, .init(
            clientID: "ours", redirectURI: "daypost://done", authorizationURL: URL(string: "https://a.example/auth"),
            tokenURL: URL(string: "https://a.example/token"), scope: "read write"
        ))
        XCTAssertEqual(browser?.flow, .browser)
        XCTAssertEqual(DiaryAIVendorSignIn.kimi.configuration(
            in: ["AIVendorSignIn_kimi": "YES|ours||https://a.example/device|https://a.example/token|"]
        )?.flow, .deviceCode)
        XCTAssertNil(DiaryAIVendorSignIn.copilot.apiKeyProvider)
        XCTAssertEqual(DiaryAIVendorSignIn.claude.apiKeyProvider, .anthropic)
    }

    func testOnlyABrieflyUnavailableProviderIsRetried() {
        XCTAssertEqual((0..<4).map { DiaryAIRetry.delay(after: .providerUnavailable, attempt: $0) }, [2, 4, 8, nil])
        XCTAssertNil(DiaryAIRetry.delay(after: .rateLimited, attempt: 0))
        XCTAssertNil(DiaryAIRetry.delay(after: .invalidKey, attempt: 0))
    }

    // MARK: Error copy and fixes

    func testEveryErrorNamesItsCauseAndHasOneFix() {
        let expectations: [(DiaryDraftError, DiaryDraftErrorAction, String)] = [
            (.missingKey, .setup, "AI isn't set up yet."),
            (.invalidKey, .updateKey, "Anthropic didn't accept this key. Check it and try again."),
            (.invalidKeyFormat, .updateKey, "That doesn't look like a key. Remove extra spaces or characters."),
            (.invalidAddress, .updateKey, "That address doesn't look right. Use a full address such as https://api.example.com/v1."),
            (.modelUnavailable, .chooseModel, "claude-x isn't available for your key."),
            (.quotaExhausted, .openConsole, "Anthropic says your account is out of credit."),
            (.rateLimited, .retry, "Anthropic is busy. Try again in a minute."),
            (.providerUnavailable, .retry, "Anthropic is having trouble. Try again later."),
            (.network("x"), .retry, "Couldn't reach Anthropic. Check your connection."),
            (.rejected("Too long."), .retry, "Anthropic rejected the request. Too long."),
            (.refused, .retry, "The model declined to write this draft."),
            (.emptyResponse, .retry, "Anthropic returned no text. Try again."),
            (.noData, .none, "Nothing to draft from yet. Add a note or a photo first."),
        ]
        for (error, action, copy) in expectations {
            XCTAssertEqual(error.action, action, "\(error)")
            XCTAssertEqual(error.message(provider: .anthropic, model: "claude-x"), copy)
            XCTAssertFalse(copy.contains("Settings"), "no copy sends people to another screen")
        }
        XCTAssertEqual(DiaryDraftError.modelUnavailable.message(provider: .openAI), "This model isn't available for your key.")
        XCTAssertEqual(DiaryDraftError.invalidKey.message(provider: .custom), "Your server didn't accept this key. Check it and try again.")
        // Without a provider in hand the copy still reads.
        XCTAssertEqual(DiaryDraftError.network("x").errorDescription, "Couldn't reach the provider. Check your connection.")
        XCTAssertEqual(DiaryDraftError.rateLimited.errorDescription, "The provider is busy. Try again in a minute.")
    }

    func testContinueAnywayIsOnlyForQuotaAndConnection() {
        let all: [DiaryDraftError] = [
            .noData, .missingKey, .invalidKey, .invalidKeyFormat, .invalidAddress, .modelUnavailable, .rateLimited,
            .quotaExhausted, .providerUnavailable, .network("x"), .rejected("x"), .refused, .emptyResponse,
        ]
        XCTAssertEqual(all.filter(\.allowsContinueAnyway), [.quotaExhausted, .network("x")])
    }

    func testProvidersDescribeThemselves() {
        XCTAssertEqual(DiaryAIProvider.allCases, [.anthropic, .openAI, .gemini, .openRouter, .xAI, .kimi, .custom])
        XCTAssertEqual(DiaryAIProvider.openRouter.keyPageHost, "openrouter.ai")
        XCTAssertEqual(DiaryAIProvider.anthropic.keyPageHost, "console.anthropic.com")
        XCTAssertEqual(DiaryAIProvider.openAI.keyPageHost, "platform.openai.com")
        XCTAssertEqual(DiaryAIProvider.gemini.keyPageHost, "aistudio.google.com")
        XCTAssertNil(DiaryAIProvider.custom.keyPage)
        XCTAssertEqual(DiaryAIProvider.custom.defaultModel, "")
        XCTAssertTrue(DiaryAIProvider.custom.needsBaseURL)
        for provider in DiaryAIProvider.allCases {
            XCTAssertFalse(provider.pickerSubtitle.isEmpty)
            XCTAssertFalse(provider.keyPlaceholder.isEmpty)
            XCTAssertFalse(provider.displayName.isEmpty)
        }
    }
}

/// Holds an async script call until the test lets it go.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
