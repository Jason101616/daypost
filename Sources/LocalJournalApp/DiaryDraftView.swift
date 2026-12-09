import LocalJournalCore
import SwiftUI

enum DiaryDraftGatherError: LocalizedError {
    case footprintDownloading
    case footprintUnreadable

    var errorDescription: String? {
        switch self {
        case .footprintDownloading: "This day's footprint is still downloading from iCloud. Try again shortly."
        case .footprintUnreadable: "This day's footprint could not be read, so nothing was sent."
        }
    }
}

extension JournalAppModel {
    /// What a draft for the selected entry's day is built from. Reads
    /// footprint and photo metadata only, and asks for no new permission.
    func diaryDraftContext(day: Date, title: String, text: String) async throws -> DiaryDraftContext {
        #if os(iOS)
        if #available(iOS 18.0, *) { await FootprintRecordedDays.refresh(model: self) }
        #endif
        let date = FootprintRouter.dayString(forCalendarDate: day)
        let hidden = selectedEntry.sidecar.hiddenMedia
        var media = visibleDayMedia + selectedEntry.sidecar.pinnedMedia
        media.removeAll { ref in
            hidden.contains { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) }
        }
        let footprints = FootprintStore(rootURL: store.rootURL)
        let footprint: FootprintDay?
        do {
            footprint = try await Task.detached(priority: .userInitiated) { try footprints.day(date) }.value
        } catch JournalRootDocumentError.notYetDownloaded {
            throw DiaryDraftGatherError.footprintDownloading
        } catch {
            throw DiaryDraftGatherError.footprintUnreadable
        }
        return DiaryDraftContext.make(
            date: date,
            timeZone: footprint.flatMap { TimeZone(identifier: $0.timeZone) } ?? .current,
            footprint: footprint,
            placeNames: locationNames,
            media: media,
            title: title,
            existingText: text,
            includeLocations: isLocationSurfacesEnabled
        )
    }
}

/// Setup when needed, then consent, generation and preview. The entry is
/// only touched when the user taps "Add to Entry"; closing the sheet
/// discards the draft.
struct DiaryDraftSheet: View {
    var loadContext: @MainActor () async throws -> DiaryDraftContext
    /// Returns false when the entry changed underneath the sheet.
    var onAdd: (String) -> Bool
    var onClose: () -> Void

    @State private var settings = DiaryAISettings.shared
    @State private var phase = Phase.preparing
    @State private var attempt = 0
    @State private var addFailed = false
    @State private var showsExactText = true
    @State private var chatGPTConsentAccount: String?
    @State private var draftingWithChatGPT = false
    #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
    @State private var showsChatGPT = false
    #endif
    @Environment(\.openURL) private var openURL

    private enum Phase {
        case preparing
        case setup(DiaryAISetupModel)
        case consent(DiaryDraftContext)
        case generating
        case retrying(seconds: Int, attempt: Int)
        case ready(DiaryDraft)
        case failed(message: String, detail: String?, action: DiaryDraftErrorAction)
    }

    private var language: String { Locale.preferredLanguages.first ?? "en" }

    var body: some View {
        Group {
            if case let .setup(model) = phase {
                DiaryAISetupView(model: model, offersDraft: true) { draftNow in
                    if draftNow { attempt += 1 } else { onClose() }
                }
            } else {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Draft with AI").font(.title3.weight(.semibold))
                        Spacer()
                        Button("Close") { onClose() }
                            .accessibilityIdentifier("ai-draft-close")
                    }
                    content
                }
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 460, idealHeight: 560)
        #endif
        #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
        .sheet(isPresented: $showsChatGPT) {
            DiaryChatGPTPlanView {
                showsChatGPT = false
                attempt += 1
            }
        }
        #endif
        .task(id: attempt) { await run() }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .preparing, .setup:
            waiting("Gathering the day…")
        case let .consent(context):
            consent(context)
        case .generating:
            waiting("Writing with \(draftingWithChatGPT ? "ChatGPT" : settings.providerLabel)…")
        case let .ready(draft):
            preview(draft)
        case let .retrying(seconds, attempt):
            waiting("\(settings.providerLabel) is busy. Retry in \(seconds)s (\(attempt)/\(DiaryAIRetry.delays.count))")
        case let .failed(message, detail, action):
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("ai-draft-error")
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            fixButton(for: action)
            #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
            if draftingWithChatGPT {
                Button("Manage ChatGPT Plan") { showsChatGPT = true }
            }
            #endif
        }
    }

    /// The one button that fixes the failure.
    @ViewBuilder
    private func fixButton(for action: DiaryDraftErrorAction) -> some View {
        switch action {
        case .setup:
            fix("Set up AI", id: "ai-draft-fix-setup") { phase = .setup(settings.setupModel()) }
        case .updateKey:
            fix("Update key", id: "ai-draft-fix-key") { phase = .setup(settings.setupModel(startingAt: .key)) }
        case .chooseModel:
            fix("Choose another model", id: "ai-draft-fix-model") {
                phase = .setup(settings.setupModel(startingAt: .model))
            }
        case .openConsole:
            if let page = settings.provider.keyPage, let host = settings.provider.keyPageHost {
                fix("Open \(host)", id: "ai-draft-fix-console") { openURL(page) }
            } else {
                fix("Try Again", id: "ai-draft-retry") { attempt += 1 }
            }
        case .retry:
            fix("Try Again", id: "ai-draft-retry") { attempt += 1 }
        case .none:
            EmptyView()
        }
    }

    private func fix(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier(id)
    }

    private func waiting(_ title: String) -> some View {
        ProgressView(title).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func consent(_ context: DiaryDraftContext) -> some View {
        let provider = draftingWithChatGPT ? "ChatGPT" : settings.providerLabel
        let billing = draftingWithChatGPT
            ? "OpenAI handles it under its own terms and uses your ChatGPT plan or available credits."
            : "\(provider) handles it under its own terms and bills your account."
        let prompt = DiaryDraftPrompt.build(context: context, language: language, tone: settings.tone)
        return VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("What will be sent to \(provider)").font(.headline)
                    Text("""
                    Daypost sends, from this device:

                    • Place names and times from your day, and trips
                    • Photo and video times and place names. No images, file names or coordinates
                    • This entry's title and text, the date, your language and tone

                    \(billing) Daypost has no server in between. This preview appears before your first draft with each connection.
                    """)
                    .fixedSize(horizontal: false, vertical: true)
                    DisclosureGroup("Exactly what will be sent for this day", isExpanded: $showsExactText) {
                        Text("\(prompt.system)\n\n\(prompt.user)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Button("Not Now") { onClose() }
                Spacer()
                Button("Send and Draft") {
                    #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
                    if let account = chatGPTConsentAccount {
                        DiaryChatGPTDrafts.setConsent(true, account: account)
                    } else {
                        settings.recordConsent()
                    }
                    #else
                    settings.recordConsent()
                    #endif
                    Analytics.shared.log(.aiSetupStep(step: .consentAgreed))
                    attempt += 1
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("ai-draft-agree")
            }
        }
    }

    private func preview(_ draft: DiaryDraft) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ScrollView {
                Text(draft.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("ai-draft-text")
            }
            Text(addFailed
                ? "This entry changed while the draft was open. Copy the text, close, and paste it in."
                : draft.isTruncated
                    ? "The draft was cut short. Nothing is saved until you add it."
                    : "AI can get things wrong. Nothing is saved until you add it; edit it freely afterwards.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Picker("Tone", selection: $settings.tone) {
                Text("Plain").tag(DiaryDraftTone.plain)
                Text("Warm").tag(DiaryDraftTone.warm)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("ai-draft-tone")
            HStack {
                Button("Draft Again") { attempt += 1 }
                Spacer()
                Button("Copy") { PlatformOpen.copyText(draft.text) }
                Button("Add to Entry") { addFailed = !onAdd(draft.text) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("ai-draft-add")
            }
        }
    }

    /// Gathers the day afresh each time, so what is sent matches the entry
    /// and settings at that moment.
    private func run() async {
        addFailed = false
        chatGPTConsentAccount = nil
        draftingWithChatGPT = false
        #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
        if let selection = DiaryChatGPTDrafts.selection {
            await runChatGPT(selection)
            return
        }
        #endif
        if case .setup = phase, !settings.isEnabled { return }
        phase = .preparing
        do {
            // Not set up yet: set up here first, then carry on with this day.
            guard settings.isEnabled, let key = settings.activeKey else {
                phase = .setup(settings.setupModel(startingAt: settings.resumeStep))
                return
            }
            let context = try await loadContext()
            try Task.checkCancellation()
            guard !context.isEmpty else { throw DiaryDraftError.noData }
            guard settings.hasConsented else {
                phase = .consent(context)
                Analytics.shared.log(.aiSetupStep(step: .consentShown))
                return
            }
            Analytics.shared.log(.aiDraftRequested)
            let draft = try await generate(context, key: key)
            try Task.checkCancellation()
            settings.recordDraft()
            phase = .ready(draft)
            Analytics.shared.log(.aiDraftSucceeded)
        } catch is CancellationError {
            return
        } catch let failure as DiaryAIFailure {
            fail(failure.error, detail: failure.detail)
        } catch let error as DiaryDraftError {
            fail(error, detail: nil)
        } catch {
            Analytics.shared.log(.aiDraftFailed(errorClass: AnalyticsAIFailure(error)))
            phase = .failed(
                message: (error as? LocalizedError)?.errorDescription ?? "The draft did not finish.",
                detail: nil, action: .retry
            )
        }
    }

    #if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
    private func runChatGPT(_ selection: DiaryChatGPTDrafts.Selection) async {
        draftingWithChatGPT = true
        phase = .preparing
        do {
            let context = try await loadContext()
            try Task.checkCancellation()
            guard !context.isEmpty else { throw DiaryDraftError.noData }
            guard DiaryChatGPTDrafts.hasConsented(selection.account) else {
                chatGPTConsentAccount = selection.account
                phase = .consent(context)
                return
            }
            phase = .generating
            let account = try await DiaryChatGPTDrafts.accounts.ready(selection.account)
            try Task.checkCancellation()
            guard DiaryChatGPTDrafts.selection == selection,
                  DiaryChatGPTDrafts.hasConsented(selection.account) else { throw CancellationError() }
            let prompt = DiaryDraftPrompt.build(context: context, language: language, tone: settings.tone)
            Analytics.shared.log(.aiDraftRequested)
            let draft = try await DiaryChatGPTDrafts.plan.draft(prompt: prompt, model: selection.model, account: account)
            try Task.checkCancellation()
            settings.recordDraft()
            phase = .ready(draft)
            Analytics.shared.log(.aiDraftSucceeded)
        } catch is CancellationError {
            return
        } catch {
            Analytics.shared.log(.aiDraftFailed(errorClass: AnalyticsAIFailure(error)))
            let message = (error as? DiaryDraftError)?.message(providerName: "ChatGPT", model: selection.model)
                ?? (error as? DiaryChatGPTPlan.Failure)?.errorDescription
                ?? (error as? DiaryDraftGatherError)?.errorDescription
                ?? "ChatGPT could not finish the draft. Please try again."
            phase = .failed(message: message, detail: nil, action: .retry)
        }
    }
    #endif

    private func fail(_ error: DiaryDraftError, detail: String?) {
        // A rejection already says what the provider answered.
        let isRejection = if case .rejected = error { true } else { false }
        Analytics.shared.log(.aiDraftFailed(errorClass: AnalyticsAIFailure(error)))
        phase = .failed(
            message: error.message(providerName: settings.providerLabel, model: settings.model),
            detail: isRejection ? nil : detail, action: error.action
        )
    }

    /// Asks for the draft, waiting and trying again while the provider is
    /// briefly down.
    private func generate(_ context: DiaryDraftContext, key: String) async throws -> DiaryDraft {
        var attempt = 0
        while true {
            phase = .generating
            do {
                #if DEBUG || UI_TEST_SUPPORT
                if DiaryAISetupChecker.isScripted {
                    try await Task.sleep(for: .milliseconds(500))
                    return DiaryDraft(text: "A quiet day, written down.", isTruncated: false)
                }
                #endif
                return try await DiaryDraftService().draftReportingDetail(
                    context: context,
                    provider: settings.provider,
                    baseURL: settings.baseURL,
                    apiFormat: settings.apiFormat,
                    model: settings.model,
                    apiKey: key,
                    language: language,
                    tone: settings.tone,
                    fallbacks: settings.fallbackRoutes()
                )
            } catch let failure as DiaryAIFailure {
                guard let delay = DiaryAIRetry.delay(after: failure.error, attempt: attempt) else { throw failure }
                attempt += 1
                for seconds in stride(from: delay, to: 0, by: -1) {
                    phase = .retrying(seconds: seconds, attempt: attempt)
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }
    }
}
