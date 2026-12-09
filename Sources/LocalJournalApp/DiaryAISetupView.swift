import LocalJournalCore
import SwiftUI

/// Provider, key, model, connected. One flow for every place that needs AI:
/// the draft sheet, Settings, and the fix buttons on a failed draft.
struct DiaryAISetupView: View {
    @Bindable var model: DiaryAISetupModel
    /// Offer "Draft this day" once connected (from a draft, not from Settings).
    var offersDraft: Bool
    /// Called when the person leaves; true when they asked to draft now.
    var onFinish: (_ draftNow: Bool) -> Void

    @State private var isRevealed = false
    @State private var showsAddress = false
    @State private var discard: (() -> Void)?
    @State private var tested: TestedModel?
    @State private var signIn: DiaryOpenRouterSignIn?
    @State private var signingIn: DiaryAIVendorSignIn?
    #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
    @State private var showsChatGPT = false
    #endif
    @State private var signInCode = ""
    @State private var signInError: String?
    @FocusState private var focus: Field?
    @Environment(\.openURL) private var openURL

    private enum Field { case address, key, model, search }

    private struct TestedModel: Identifiable { var id: String }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch model.step {
                    case .notice: noticeStep
                    case .provider: providerStep
                    case .key: keyStep
                    case .model: modelStep
                    case .connected: connectedStep
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .interactiveDismissDisabled(model.hasUnsavedKey)
        .confirmationDialog(
            "Discard this key?",
            isPresented: Binding(get: { discard != nil }, set: { if !$0 { discard = nil } }),
            titleVisibility: .visible
        ) {
            Button("Discard", role: .destructive) {
                model.keyText = ""
                discard?()
            }
            Button("Keep editing", role: .cancel) {}
        }
        .sheet(item: $tested) { item in
            DiaryAIQuickTestView(model: model, modelID: item.id) { tested = nil }
                .aiSheetSize()
        }
        .sheet(item: $signingIn) { vendor in
            if let configuration = DiaryAIVendorSignIns.configuration(vendor) {
                DiaryAIVendorSignInView(vendor: vendor, configuration: configuration) { _ in signingIn = nil }
                    .aiSheetSize()
            }
        }
        #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
        .sheet(isPresented: $showsChatGPT) {
            DiaryChatGPTPlanView {
                showsChatGPT = false
                if offersDraft, DiaryChatGPTDrafts.selection != nil { onFinish(true) }
            }
        }
        #endif
        .animation(.easeOut(duration: 0.18), value: model.step)
        .onChange(of: model.step) { _, step in
            focusFirstField(step)
        }
        .onAppear { focusFirstField(model.step) }
        .task(id: model.step) {
            if model.step == .model { await model.loadModels() }
        }
    }

    private func focusFirstField(_ step: DiaryAISetupModel.Step) {
        focus = step == .key ? (model.provider.needsBaseURL ? .address : .key) : nil
    }

    /// Leaving a typed key behind asks first.
    private func leave(_ action: @escaping () -> Void) {
        if model.hasUnsavedKey { discard = action } else { action() }
    }

    // MARK: Header

    private var title: String {
        switch model.step {
        case .notice: "AI Data Sharing"
        case .provider: "Set up AI"
        case .key: model.provider.displayName
        case .model: "Model"
        case .connected: ""
        }
    }

    private var header: some View {
        ZStack {
            Text(title).font(.headline)
            HStack {
                switch model.step {
                case .notice, .provider:
                    Button("Cancel") { onFinish(false) }
                        .accessibilityIdentifier("ai-setup-cancel")
                case .key, .model:
                    Button { leave { model.back() } } label: { Label("Back", systemImage: "chevron.left") }
                        .accessibilityIdentifier("ai-setup-back")
                case .connected:
                    EmptyView()
                }
                Spacer()
                if model.step == .model {
                    Button("Done") { model.confirmModel() }
                        .font(.body.weight(.semibold))
                        .disabled(!model.canFinishModel)
                        .accessibilityIdentifier("ai-setup-done")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .overlay(alignment: .bottom) { Divider() }
    }

    // MARK: Notice

    private var noticeStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Please check how your data is handled before adding a provider.")
                .foregroundStyle(FootprintPalette.secondary)
            noticeBlock(
                "Daypost collects nothing",
                "Daypost runs no server and receives none of your data. Your journal stays on your devices and in your own iCloud."
            )
            noticeBlock(
                "What is sent when you ask for a draft",
                """
                • Place names and times from your day, and trips
                • Photo and video times and place names. Never images, file names or coordinates
                • The entry's title and text, the date, your language and tone
                """
            )
            noticeBlock(
                "What is sent when you import a guide in Trips",
                "The guide's text, the city and your language. Not your journal or your location."
            )
            noticeBlock(
                "Who receives it",
                "Only the provider you choose: Anthropic, OpenAI, Google Gemini, OpenRouter, xAI, Kimi, or a server you enter. Each has its own terms and privacy policy, and bills your account."
            )
            noticeBlock(
                "Model lists",
                "If a provider's list is unavailable, Daypost may read the public catalog at models.dev. That request carries no key and nothing from your journal."
            )
            noticeBlock(
                "You decide",
                "Nothing is sent until you ask. Before the first draft you see exactly what will go, and you can remove your key at any time."
            )
            Button("I Understand & Agree") { model.acceptNotice() }
                .buttonStyle(FootprintPrimaryButtonStyle())
                .accessibilityIdentifier("ai-setup-agree")
            Button("Cancel") { onFinish(false) }
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
        }
    }

    private func noticeBlock(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.weight(.bold))
            Text(text)
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Step 1

    private var providerStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Draft your diary with your own AI account. Your key stays on this device.")
                .foregroundStyle(FootprintPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            sectionTitle("Choose provider")
            ForEach(DiaryAIProvider.allCases) { provider in
                Button {
                    Analytics.shared.log(.aiSetupStep(step: .providerSelected))
                    model.choose(provider)
                } label: {
                    HStack(spacing: 12) {
                        Text(provider == .custom ? "+" : String(provider.displayName.prefix(1)))
                            .font(.headline.weight(.black))
                            .foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(FootprintPalette.night, in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(provider.displayName).font(.body.weight(.semibold))
                                if provider == .anthropic {
                                    Text("Recommended")
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(provider.pickerSubtitle).font(.footnote).foregroundStyle(FootprintPalette.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                    .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
                    .contentShape(RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ai-setup-provider-\(provider.rawValue)")
            }
            sectionTitle("Sign in with an account")
            ForEach(DiaryAIVendorSignIn.allCases) { vendor in
                #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
                if vendor == .chatGPT {
                    Button("Continue with ChatGPT") { showsChatGPT = true }
                        .accessibilityIdentifier("ai-setup-chatgpt-plan")
                } else {
                    vendorRow(vendor)
                }
                #else
                vendorRow(vendor)
                #endif
            }
            Text("Your provider bills your account. For a compatible relay of Anthropic or OpenAI, choose that protocol, then set a custom API base.")
                .fixedSize(horizontal: false, vertical: true)
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
        }
    }

    /// Account sign-ins wait for each vendor's permission; the row says so and
    /// leads to the API key instead.
    private func vendorRow(_ vendor: DiaryAIVendorSignIn) -> some View {
        let configured = DiaryAIVendorSignIns.configuration(vendor) != nil
        let signedIn = configured && DiaryAIVendorSignIns.tokens.token(for: vendor) != nil
        return Button {
            if configured {
                signingIn = vendor
            } else if let provider = vendor.apiKeyProvider {
                model.choose(provider)
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(vendor.displayName).font(.subheadline.weight(.semibold))
                    Text(signedIn ? "Signed in" : configured ? "Sign in on \(vendor.displayName)'s page"
                        : vendor.apiKeyProvider.map { "Sign-in coming soon. Use a \($0.shortName) API key" }
                        ?? "Sign-in coming soon")
                        .font(.footnote)
                        .foregroundStyle(FootprintPalette.secondary)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
                if configured || vendor.apiKeyProvider != nil {
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(FootprintPalette.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!configured && vendor.apiKeyProvider == nil)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ai-setup-vendor-\(vendor.rawValue)")
    }

    /// OpenRouter's own sign-in: a code from the browser becomes a key.
    private var openRouterSignIn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button("Sign in with OpenRouter") {
                let attempt = DiaryOpenRouterSignIn()
                signIn = attempt
                signInCode = ""
                signInError = nil
                openURL(attempt.authorizationURL)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("ai-setup-openrouter-signin")
            if let signIn {
                HStack(spacing: 8) {
                    TextField("Paste the code OpenRouter shows", text: $signInCode)
                        .plainTextEntry()
                        .fieldBox()
                        .accessibilityIdentifier("ai-setup-openrouter-code")
                    Button("Use code") { redeem(signIn) }
                        .buttonStyle(.borderedProminent)
                        .disabled(signInCode.trimmingCharacters(in: .whitespaces).isEmpty || model.isChecking)
                }
            }
            if let signInError {
                Text(signInError).font(.footnote).foregroundStyle(DiaryAIColors.bad)
            }
            Text("Or paste an API key below.").font(.footnote).foregroundStyle(FootprintPalette.secondary)
        }
    }

    private func redeem(_ attempt: DiaryOpenRouterSignIn) {
        let code = signInCode
        signInError = nil
        Task {
            do {
                let key = try await attempt.exchange(code: code)
                guard model.provider == .openRouter, model.step == .key else { return }
                model.keyText = key
                signIn = nil
                await model.submitKey()
            } catch {
                signInError = "OpenRouter didn't accept that code. Sign in again and paste the new one."
            }
        }
    }

    // MARK: Step 2

    private var keyStep: some View {
        let provider = model.provider
        return VStack(alignment: .leading, spacing: 14) {
            if provider == .openRouter { openRouterSignIn }
            if provider.needsBaseURL {
                Text("Server address").font(.subheadline.weight(.semibold))
                addressFields
            }
            Text(provider == .custom ? "API key (optional)" : "API key").font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                Group {
                    if isRevealed {
                        TextField(provider.keyPlaceholder, text: $model.keyText).font(.body.monospaced())
                    } else {
                        SecureField(provider.keyPlaceholder, text: $model.keyText)
                    }
                }
                .plainTextEntry()
                .focused($focus, equals: .key)
                .disabled(model.isChecking)
                .accessibilityIdentifier("ai-setup-key")
                Button { isRevealed.toggle() } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye").foregroundStyle(FootprintPalette.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRevealed ? "Hide key" : "Show key")
                .accessibilityIdentifier("ai-setup-reveal")
            }
            .fieldBox()

            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in model.keyText = text }
            }
            .buttonBorderShape(.capsule)
            .tint(FootprintPalette.night)
            .disabled(model.isChecking)
            .accessibilityIdentifier("ai-setup-paste")

            Text("Stored in this device's Keychain. Never sent anywhere except \(provider.shortName).")
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let page = provider.keyPage, let host = provider.keyPageHost {
                Button("Get a key at \(host)") { openURL(page) }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("ai-setup-get-key")
            }

            if provider.acceptsCustomBase {
                DisclosureGroup("Custom API base (optional)", isExpanded: $showsAddress) {
                    VStack(alignment: .leading, spacing: 12) { addressFields }
                        .padding(.top, 10)
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("ai-setup-custom-base")
                .onAppear { if !model.baseURLText.isEmpty { showsAddress = true } }
            }

            keyStatus

            Button { Task { await model.submitKey() } } label: {
                HStack(spacing: 8) {
                    if model.isChecking { ProgressView().tint(.white) }
                    Text(model.isChecking ? "Checking key…" : "Continue")
                }
            }
            .buttonStyle(FootprintPrimaryButtonStyle())
            .disabled(!model.canContinueKey)
            .accessibilityIdentifier("ai-setup-continue")
        }
    }

    @ViewBuilder
    private var addressFields: some View {
        TextField(model.provider.officialBaseURL?.absoluteString ?? "https://api.deepseek.com", text: $model.baseURLText)
            .plainTextEntry()
            .focused($focus, equals: .address)
            .disabled(model.isChecking)
            .fieldBox()
            .font(.body)
            .accessibilityIdentifier("ai-setup-address")
        Toggle("Add /v1 automatically", isOn: $model.appendsV1)
            .font(.subheadline)
            .accessibilityIdentifier("ai-setup-append-v1")
        if model.provider != .anthropic {
            Picker("API format", selection: $model.apiFormat) {
                ForEach(DiaryAIAPIFormat.allCases) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("ai-setup-api-format")
        }
        Text("The key you type here is kept for this address only.")
            .font(.caption)
            .foregroundStyle(FootprintPalette.secondary)
    }

    @ViewBuilder
    private var keyStatus: some View {
        switch model.keyCheck {
        case .valid:
            Label("Key works", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DiaryAIColors.good)
                .accessibilityIdentifier("ai-setup-valid")
        case .saveFailed:
            problem("The Keychain didn't save the key.") {
                Button("Try again") { Task { await model.submitKey() } }
            }
        case let .invalid(error):
            problem(error.message(providerName: model.provider.shortName), detail: model.failureDetail) {
                fixButtons(for: error)
            }
        case .idle, .checking:
            EmptyView()
        }
    }

    private func problem(
        _ text: String, detail: String? = nil, @ViewBuilder fixes: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "exclamationmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DiaryAIColors.bad)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ai-setup-error")
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(FootprintPalette.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("ai-setup-error-detail")
            }
            HStack(spacing: 10) { fixes() }
                .buttonStyle(.bordered)
                .controlSize(.regular)
        }
    }

    /// Every failure that can be fixed offers the fix.
    @ViewBuilder
    private func fixButtons(for error: DiaryDraftError) -> some View {
        let retry = Button("Try again") { Task { await model.submitKey() } }
            .accessibilityIdentifier("ai-setup-retry")
        let anyway = Button("Continue anyway") { Task { await model.continueAnyway() } }
            .accessibilityIdentifier("ai-setup-anyway")
        switch error {
        case .invalidKey:
            if let page = model.provider.keyPage, let host = model.provider.keyPageHost {
                Button("Open \(host)") { openURL(page) }.accessibilityIdentifier("ai-setup-open-console")
            } else {
                Button("Edit key") { focus = .key }
            }
        case .invalidKeyFormat:
            Button("Clear") { model.keyText = ""; focus = .key }.accessibilityIdentifier("ai-setup-clear")
        case .invalidAddress:
            Button("Edit address") { focus = .address }.accessibilityIdentifier("ai-setup-edit-address")
        case .quotaExhausted:
            if let page = model.provider.keyPage, let host = model.provider.keyPageHost {
                Button("Open \(host)") { openURL(page) }.accessibilityIdentifier("ai-setup-open-console")
            }
            anyway
        case .network:
            retry
            anyway
        default:
            retry
        }
    }

    // MARK: Step 3

    private var modelStep: some View {
        let listing = model.listing
        return VStack(alignment: .leading, spacing: 14) {
            if model.isLoadingModels {
                ProgressView("Loading models…").frame(maxWidth: .infinity, minHeight: 120)
                Text("Fetching the list from your provider…")
                    .font(.footnote)
                    .foregroundStyle(FootprintPalette.secondary)
                    .frame(maxWidth: .infinity)
            } else {
                if !model.models.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(FootprintPalette.secondary)
                        TextField("Search models", text: $model.searchText)
                            .plainTextEntry()
                            .focused($focus, equals: .search)
                            .accessibilityIdentifier("ai-setup-search")
                    }
                    .fieldBox()
                }
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if let note = listNote {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(model.listSource == .provider ? DiaryAIColors.good : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("ai-setup-list-note")
                    }
                    Spacer(minLength: 0)
                    Button(model.models.isEmpty ? "Retry" : "Refresh") { Task { await model.refresh() } }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .accessibilityIdentifier("ai-setup-refresh")
                }
                if !listing.recommended.isEmpty {
                    sectionTitle("Recommended")
                    ForEach(listing.recommended, id: \.self) { modelRow($0, isDefault: $0 == listing.defaultModel) }
                }
                if !listing.others.isEmpty {
                    sectionTitle("All models (\(listing.matching))")
                    LazyVStack(spacing: 0) {
                        ForEach(listing.others, id: \.self) { modelRow($0, isDefault: false) }
                    }
                    if listing.isCut {
                        Text("Showing \(listing.others.count) of \(listing.matching). Type more to narrow the search.")
                            .font(.footnote)
                            .foregroundStyle(FootprintPalette.secondary)
                    }
                }
                if !model.searchText.isEmpty, listing.recommended.isEmpty, listing.others.isEmpty {
                    Text("No models match. Enter its ID instead.")
                        .foregroundStyle(FootprintPalette.secondary)
                        .accessibilityIdentifier("ai-setup-no-match")
                }
                if model.isEnteringModelID {
                    HStack(spacing: 8) {
                        TextField(model.provider == .custom ? "deepseek-chat" : "Model ID", text: $model.manualModelID)
                            .plainTextEntry()
                            .focused($focus, equals: .model)
                            .accessibilityIdentifier("ai-setup-model-id")
                        if !model.chosenModel.isEmpty { testButton(model.chosenModel) }
                    }
                    .fieldBox()
                } else {
                    Button("Add Model Manually") { model.enterModelID(); focus = .model }
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("ai-setup-enter-id")
                }
            }
        }
    }

    /// Says when the list is not the provider's own, or what Refresh found.
    private var listNote: String? {
        if let note = model.refreshNote { return note }
        switch model.listSource {
        case .provider: return nil
        case .publicCatalog: return "Your provider's list was unavailable. Showing the public model catalog."
        case .builtIn: return "Couldn't load your list. Showing the built-in models."
        case .kept:
            return model.models.isEmpty
                ? "Couldn't get a model list. Retry, or enter the model ID."
                : "Couldn't load your list. Showing the one from before."
        }
    }

    private func testButton(_ id: String) -> some View {
        Button { tested = TestedModel(id: id) } label: {
            Image(systemName: "bolt").frame(width: 40, height: 40).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(FootprintPalette.secondary)
        .accessibilityLabel("Quick Test \(id)")
        .accessibilityIdentifier("ai-setup-test-\(id)")
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.bold))
            .foregroundStyle(FootprintPalette.secondary)
            .padding(.top, 4)
    }

    private func modelRow(_ id: String, isDefault: Bool) -> some View {
        let isChosen = !model.isEnteringModelID && model.selectedModel == id
        return HStack(spacing: 4) {
            Button { model.chooseListedModel(id) } label: {
                HStack(spacing: 10) {
                    Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                        .foregroundStyle(isChosen ? FootprintPalette.night : Color(white: 0.7))
                    Text(id).font(.body.monospaced()).lineLimit(1).minimumScaleFactor(0.7)
                        .truncationMode(.middle)
                    Spacer()
                    if isDefault {
                        Text("Default")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 8).padding(.vertical, 2)
                            .background(FootprintPalette.card, in: Capsule())
                    }
                }
                .frame(minHeight: 40)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
            .accessibilityIdentifier("ai-setup-model-\(id)")
            testButton(id)
        }
    }

    // MARK: Connected

    private var connectedStep: some View {
        VStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56))
                .foregroundStyle(DiaryAIColors.good)
                .padding(.top, 40)
            Text("Connected to \(model.provider == .custom ? "your server" : model.provider.displayName)")
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("ai-setup-connected")
            Text(model.connection?.model ?? "")
                .font(.body.monospaced())
                .foregroundStyle(FootprintPalette.secondary)
            Spacer(minLength: 24)
            if offersDraft {
                Button("Draft this day") { onFinish(true) }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .accessibilityIdentifier("ai-setup-draft")
                Button("Not now") { onFinish(false) }
                    .font(.body.weight(.semibold))
                    .accessibilityIdentifier("ai-setup-not-now")
            } else {
                Button("Done") { onFinish(false) }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .accessibilityIdentifier("ai-setup-finish")
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private extension View {
    /// Keys, addresses and model IDs must not be corrected or capitalised.
    func plainTextEntry() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never).autocorrectionDisabled().textContentType(.oneTimeCode)
        #else
        self.autocorrectionDisabled()
        #endif
    }

    func fieldBox() -> some View {
        self.padding(.horizontal, 14)
            .frame(minHeight: 50)
            .background(RoundedRectangle(cornerRadius: 14).stroke(Color(white: 0.82), lineWidth: 2))
    }

}

/// Sends one tiny request to a model and shows what came back.
struct DiaryAIQuickTestView: View {
    var model: DiaryAISetupModel
    var modelID: String
    var onClose: () -> Void

    @State private var result: DiaryAIQuickTest?
    @State private var started = Date()
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Quick Test").font(.title3.weight(.semibold))
                Spacer()
                Button("Close", action: onClose).accessibilityIdentifier("ai-test-close")
            }
            Text(modelID).font(.callout.monospaced()).foregroundStyle(FootprintPalette.secondary)
            if let result {
                outcome(result)
                Button("Run again") { attempt += 1 }.buttonStyle(.bordered)
            } else {
                TimelineView(.periodic(from: started, by: 1)) { context in
                    ProgressView("Testing… \(max(0, Int(context.date.timeIntervalSince(started))))s")
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            }
            Spacer()
            Text("Sends one short test message. Nothing from your journal. Your provider may charge a few tokens.")
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .presentationDetents([.medium, .large])
        .task(id: attempt) {
            result = nil
            started = Date()
            result = try? await model.quickTest(modelID)
        }
    }

    @ViewBuilder
    private func outcome(_ test: DiaryAIQuickTest) -> some View {
        switch test.result {
        case let .success(reply):
            Label("Replied in \(String(format: "%.1f", test.seconds))s", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DiaryAIColors.good)
            ScrollView {
                Text(reply.isEmpty ? "(empty reply)" : reply)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("ai-test-reply")
            }
            .frame(maxHeight: 160)
        case let .failure(failure):
            Label(
                failure.error.message(providerName: model.provider.shortName, model: modelID),
                systemImage: "exclamationmark.circle.fill"
            )
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DiaryAIColors.bad)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("ai-test-error")
            if let detail = failure.detail {
                Text(detail).font(.caption).foregroundStyle(FootprintPalette.secondary).textSelection(.enabled)
            }
        }
    }
}
