import LocalJournalCore
import PhotosUI
import SwiftUI

/// Importing, planning and asking, as one conversation: what you send, how it
/// is being read, and the places found, ready to review.
struct TripChatView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(JournalAppModel.self) private var journal
    var target: Trip?
    var initialText: String?
    var brief: TripBrief?
    /// Typed words are questions about the target trip.
    var asking: Bool
    var onKept: () -> Void
    var onSaved: (String) -> Void

    @State private var exchanges: [TripImportModel] = []
    @State private var draft = ""
    @State private var screenshots: [Data] = []
    @State private var picks: [PhotosPickerItem] = []
    @State private var pickingPhotos = false
    @State private var settings = DiaryAISettings.shared
    @State private var network = TripNetwork.shared
    @State private var reviewing: TripImportModel?
    @State private var listing: TripImportModel?
    @State private var connectingAI = false
    @State private var planningNew = false
    @State private var didStart = false
    @FocusState private var isTyping: Bool

    init(
        target: Trip?, initialText: String? = nil, brief: TripBrief? = nil, asking: Bool = false,
        onKept: @escaping () -> Void = {}, onSaved: @escaping (String) -> Void
    ) {
        self.target = target
        self.initialText = initialText
        self.brief = brief
        self.asking = asking
        self.onKept = onKept
        self.onSaved = onSaved
        _draft = State(initialValue: initialText ?? "")
    }

    private var hasAI: Bool {
        #if UI_TEST_SUPPORT
        if TripTestStubs.reply != nil { return true }
        #endif
        return settings.isEnabled
    }

    private var isBusy: Bool { exchanges.last?.step == .working }

    private var heading: String {
        if brief != nil { return "Plan with AI" }
        return asking ? "Ask about this trip" : "Import places"
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if exchanges.isEmpty { welcome }
                        if network.isOffline { offline }
                        ForEach(exchanges) { exchange in
                            TripExchangeView(
                                model: exchange, hasAI: hasAI,
                                review: { reviewing = $0 },
                                listPlaces: { listing = $0 },
                                connect: { connectingAI = true },
                                useScreenshots: { pickingPhotos = true },
                                useText: { isTyping = true }
                            )
                            .id(exchange.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: exchanges.last?.step) { withAnimation { proxy.scrollTo("end") } }
            }
            composer
        }
        .background(Color.white.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
        .interactiveDismissDisabled(!exchanges.isEmpty)
        .onDisappear { exchanges.forEach { $0.cancel() } }
        .photosPicker(
            isPresented: $pickingPhotos, selection: $picks, maxSelectionCount: TripImportModel.maxScreenshots,
            selectionBehavior: .ordered, matching: .images
        )
        .onChange(of: picks) { Task { await loadPicks() } }
        .sheet(item: $reviewing) { model in
            TripReviewSheet(
                model: model,
                onSaved: { id in
                    dismiss()
                    onSaved(id)
                },
                onKept: {
                    dismiss()
                    onKept()
                }
            )
            .tripSheetSize()
        }
        .sheet(item: $listing) { model in
            TripManualListSheet(model: model).tripSheetSize()
        }
        .sheet(isPresented: $connectingAI) { TripConnectAISheet() }
        .sheet(isPresented: $planningNew) {
            TripCreateView { id in
                dismiss()
                onSaved(id)
            }
            .environment(journal)
            .tripSheetSize()
        }
        .task {
            guard !didStart, brief != nil else { return }
            didStart = true
            let exchange = TripImportModel(target: nil, initialText: nil, brief: brief)
            exchanges.append(exchange)
            if hasAI { exchange.findPlaces() }
        }
    }

    private var navigationBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left").font(.body.weight(.black))
                    .frame(width: 40, height: 40)
                    .background(FootprintPalette.card, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .accessibilityIdentifier("trip-chat-close")
            Spacer()
            Text(heading).font(.subheadline.weight(.black))
                .padding(.horizontal, 16)
                .frame(minHeight: 36)
                .background(FootprintPalette.card, in: Capsule())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    // MARK: Welcome

    private var samples: [(title: String, text: String)] {
        if asking {
            return [
                ("What should I add nearby?", "What else is worth adding near the places in this trip?"),
                ("Is a day too full?", "Is any day of this trip too full? What would you move?"),
            ]
        }
        return [
            ("Sample: two days in Tokyo", "Day 1: Senso-ji early, then lunch near Ueno Park. Day 2: Meiji Shrine, then Shibuya Sky at sunset."),
            ("Sample: Kyoto cafés", "Three Kyoto coffee stops: % Arabica Higashiyama, Kurasu near Kyoto Station, and Walden Woods."),
        ]
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "sparkles").font(.title).foregroundStyle(Trail.colors[2])
                .accessibilityHidden(true)
            Text(asking ? "Ask anything about this trip" : "Turn a post into places")
                .font(.title2.weight(.black))
            if hasAI {
                Text("Try one").font(.caption.weight(.bold)).foregroundStyle(Color(white: 0.52))
                ForEach(samples, id: \.title) { sample in
                    Button {
                        draft = sample.text
                    } label: {
                        Label(sample.title, systemImage: "arrow.turn.down.right")
                            .font(.footnote.weight(.bold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 40)
                            .background(FootprintPalette.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("trip-chat-sample")
                }
            } else {
                TripNotice(
                    symbol: "sparkle", title: "Trips use your own AI",
                    message: "Connect your provider to pick places out of a guide or plan a trip. Or list the places yourself; Apple Maps still finds them.",
                    identifier: "trip-import-no-ai"
                ) {
                    HStack {
                        Button("Connect AI account") { connectingAI = true }
                            .buttonStyle(TripPillButtonStyle())
                            .accessibilityIdentifier("trip-import-connect")
                        Button("List places myself") { startList() }
                            .buttonStyle(TripPillButtonStyle(filled: false))
                            .accessibilityIdentifier("trip-import-manual")
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    private var offline: some View {
        TripNotice(
            symbol: "wifi.slash", title: "You’re offline",
            message: "Reading links, picking places and Apple Maps wait until you’re back online.",
            tone: .plain, identifier: "trip-offline"
        ) { EmptyView() }
    }

    // MARK: Composer

    private var hasLink: Bool { TripLinkReader.link(in: draft) != nil }

    private var canSend: Bool {
        !isBusy && (!screenshots.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !asking, brief == nil {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        if target == nil {
                            toolChip("Plan a trip", symbol: "plus", id: "trip-chat-plan") { planningNew = true }
                        }
                        toolChip("Screenshots", symbol: "photo.on.rectangle", id: "trip-chat-screenshots") {
                            pickingPhotos = true
                        }
                        toolChip("List myself", symbol: "list.bullet", id: "trip-chat-list") { startList() }
                    }
                }
                .scrollIndicators(.hidden)
            }
            VStack(alignment: .leading, spacing: 8) {
                if !screenshots.isEmpty {
                    token(
                        screenshots.count == 1 ? "1 screenshot" : "\(screenshots.count) screenshots",
                        symbol: "photo"
                    ) {
                        screenshots = []
                        picks = []
                    }
                } else if hasLink {
                    token("Import link", symbol: "link") { draft = "" }
                }
                TextField(
                    asking ? "Ask anything…" : "Paste a link, text or screenshot…",
                    text: $draft, axis: .vertical
                )
                .lineLimit(1...6)
                .textFieldStyle(.plain)
                .focused($isTyping)
                .accessibilityIdentifier("trip-chat-field")
                HStack(spacing: 10) {
                    Button {
                        pickingPhotos = true
                    } label: {
                        Image(systemName: "plus").font(.body.weight(.bold)).frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Attach screenshots")
                    .accessibilityIdentifier("trip-chat-attach")
                    PasteButton(payloadType: String.self) { strings in
                        guard let text = strings.first else { return }
                        Task { @MainActor in draft = text }
                    }
                    .labelStyle(.iconOnly)
                    .tint(FootprintPalette.night)
                    Spacer()
                    Button {
                        send()
                    } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.black))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(canSend ? .black : Color(white: 0.78), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier("trip-chat-send")
                }
            }
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 22))
            .overlay(RoundedRectangle(cornerRadius: 22).stroke(Color(white: 0.88)))
            .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
            Text("Answers are written by AI. Nothing is sent until you press send.")
                .font(.caption2)
                .foregroundStyle(Color(white: 0.55))
                .frame(maxWidth: .infinity)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func toolChip(_ title: String, symbol: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.caption.weight(.bold))
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .background(.white, in: Capsule())
                .overlay(Capsule().stroke(Color(white: 0.88)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private func token(_ title: String, symbol: String, remove: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Label(title, systemImage: symbol)
            Button("Remove", systemImage: "xmark", action: remove).labelStyle(.iconOnly)
        }
        .font(.caption.weight(.black))
        .padding(.horizontal, 12)
        .frame(minHeight: 32)
        .background(FootprintPalette.card, in: Capsule())
        .accessibilityIdentifier("trip-chat-token")
    }

    private func loadPicks() async {
        var images: [Data] = []
        for pick in picks {
            if let data = try? await pick.loadTransferable(type: Data.self) { images.append(data) }
        }
        screenshots = images
    }

    private func send() {
        guard canSend else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let isQuestion = asking && screenshots.isEmpty && !hasLink
        let exchange = TripImportModel(
            target: target, initialText: screenshots.isEmpty && !isQuestion ? text : nil,
            question: isQuestion ? text : nil
        )
        if !screenshots.isEmpty {
            exchange.source = .screenshots
            exchange.screenshots = screenshots
        }
        draft = ""
        screenshots = []
        picks = []
        isTyping = false
        exchanges.append(exchange)
        if hasAI { exchange.findPlaces() }
    }

    /// Without AI, whatever is in the composer becomes the list to cut down.
    private func startList() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let exchange = TripImportModel(target: target, initialText: text.isEmpty ? nil : text)
        if !screenshots.isEmpty {
            exchange.source = .screenshots
            exchange.screenshots = screenshots
        }
        draft = ""
        screenshots = []
        picks = []
        exchanges.append(exchange)
        exchange.startManualList()
        listing = exchange
    }
}

/// One thing sent and what came back.
private struct TripExchangeView: View {
    var model: TripImportModel
    var hasAI: Bool
    var review: (TripImportModel) -> Void
    var listPlaces: (TripImportModel) -> Void
    var connect: () -> Void
    var useScreenshots: () -> Void
    var useText: () -> Void

    @State private var settings = DiaryAISettings.shared
    @State private var showsSteps = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Spacer(minLength: 40)
                Text(model.userText)
                    .font(.subheadline)
                    .lineLimit(6)
                    .padding(14)
                    .background(Color(red: 0.84, green: 0.95, blue: 0.99), in: RoundedRectangle(cornerRadius: 18))
                    .accessibilityIdentifier("trip-chat-sent")
            }
            switch model.step {
            case .source: waiting
            case .consent: consent
            case .manual:
                Button("Open your list") { listPlaces(model) }
                    .buttonStyle(TripPillButtonStyle())
            case .working: working
            case .ticks: answer
            }
        }
    }

    @ViewBuilder
    private var waiting: some View {
        if let problem = model.problem {
            notice(problem)
            if hasAI {
                Button("Try again") { model.findPlaces() }
                    .buttonStyle(TripPillButtonStyle())
            }
        } else if !hasAI {
            TripNotice(
                symbol: "sparkle", title: "Trips use your own AI",
                message: "Connect your provider, then try again. Or list the places yourself.",
                identifier: "trip-import-no-ai"
            ) {
                HStack {
                    Button("Connect AI account", action: connect).buttonStyle(TripPillButtonStyle())
                    Button("List places myself") {
                        model.startManualList()
                        listPlaces(model)
                    }
                    .buttonStyle(TripPillButtonStyle(filled: false))
                }
            }
        } else {
            Button("Try again") { model.findPlaces() }
                .buttonStyle(TripPillButtonStyle())
        }
    }

    @ViewBuilder
    private func notice(_ problem: TripImportModel.Problem) -> some View {
        switch problem {
        case .linkBlocked, .linkHasNoText:
            TripNotice(
                symbol: "link",
                title: problem == .linkBlocked ? "This post needs a login to read" : "No guide text on that page",
                message: problem == .linkBlocked
                    ? "The site showed a sign-in page instead of the guide. Share screenshots of the post, or paste its text."
                    : "The page keeps its guide in pictures or loads it later. Share screenshots of the post, or paste its text.",
                tone: .warning, identifier: "trip-import-link-blocked"
            ) {
                HStack {
                    Button("Use screenshots", action: useScreenshots)
                        .buttonStyle(TripPillButtonStyle())
                        .accessibilityIdentifier("trip-import-use-screenshots")
                    Button("Paste text", action: useText)
                        .buttonStyle(TripPillButtonStyle(filled: false))
                        .accessibilityIdentifier("trip-import-use-text")
                }
            }
        case .offline:
            message("You’re offline. This waits for a connection.")
        case .notALink:
            message("That does not look like a web link.")
        case .noWordsInScreenshots:
            message("No words were found in these pictures. Try sharper screenshots, or paste the text.")
        case let .failed(text):
            message(text)
        }
    }

    private func message(_ text: String) -> some View {
        TripNotice(
            symbol: "exclamationmark", title: "Not finished", message: text,
            tone: .warning, identifier: "trip-import-error"
        ) { EmptyView() }
    }

    private var consent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Before the first send").font(.headline.weight(.black))
                .accessibilityIdentifier("trip-import-consent-title")
            Text("This goes to your \(settings.providerLabel) account (model \(settings.model)), under your key. Nothing else is sent: \(model.neverSent). Daypost has no server and keeps no copy.")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
            if let request = model.request {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Exactly what is sent · about \(request.estimatedTokens) tokens")
                        .font(.caption.weight(.black))
                        .foregroundStyle(FootprintPalette.secondary)
                    if request.isShortened {
                        Text("The text is long, so only the first \(TripExtractionRequest.maxCharacters) characters are sent.")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(FootprintPalette.noteText)
                    }
                    ScrollView {
                        Text(request.system + "\n\n" + request.user)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("trip-import-request")
                    }
                    .frame(height: 200)
                }
                .padding(12)
                .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
            }
            Button("Send to \(settings.providerLabel)") { model.agreeAndSend() }
                .buttonStyle(TripBlackButtonStyle())
                .accessibilityIdentifier("trip-import-consent")
        }
    }

    private var working: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(model.workingTitle).font(.subheadline.weight(.black))
            steps
            Button("Stop") { model.back() }
                .buttonStyle(TripPillButtonStyle(filled: false))
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.jobs) { job in
                HStack(spacing: 10) {
                    ZStack {
                        switch job.state {
                        case .done:
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(FootprintPalette.gold)
                        case .running:
                            ProgressView().controlSize(.small)
                        case .waiting:
                            Image(systemName: "circle").foregroundStyle(Color(white: 0.8))
                        }
                    }
                    .frame(width: 22, height: 22)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(job.title).font(.footnote.weight(.bold))
                        Text(job.place).font(.caption2).foregroundStyle(Color(white: 0.52))
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .animation(Motion.pop, value: model.jobs)
    }

    private var answer: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(Motion.snap) { showsSteps.toggle() }
            } label: {
                Label(model.doneTitle, systemImage: showsSteps ? "chevron.up" : "chevron.down")
                    .font(.subheadline.weight(.black))
                    .frame(minHeight: 32)
            }
            .buttonStyle(.plain)
            if showsSteps { steps }
            if !model.reply.isEmpty {
                Text(model.reply).font(.subheadline).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("trip-chat-reply")
            }
            if model.placeCount > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(model.days.flatMap(\.items).enumerated()), id: \.element.id) { index, item in
                        Text(line(index + 1, item))
                            .font(.subheadline)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Add them to a plan, or save them for later?")
                    .font(.subheadline)
                Button {
                    review(model)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.cardTitle).font(.caption).foregroundStyle(Color(white: 0.52)).lineLimit(1)
                            Text(model.placeCount == 1 ? "1 place" : "\(model.placeCount) places")
                                .font(.title3.weight(.black))
                        }
                        Spacer()
                        Image(systemName: "map.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(Trail.gradient, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .padding(14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 18))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(white: 0.9)))
                    .shadow(color: .black.opacity(0.07), radius: 6, y: 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(model.cardTitle), \(model.placeCount) places. Review")
                .accessibilityIdentifier("trip-chat-card")
                ForEach(model.days.flatMap(\.items).filter { $0.candidate != nil }.prefix(2)) { item in
                    Button {
                        model.keepOnly(item.id)
                        review(model)
                    } label: {
                        Label("Add \(item.place.name) to a plan", systemImage: "plus.circle")
                            .font(.footnote.weight(.bold))
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 34)
                            .background(FootprintPalette.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("trip-chat-suggestion")
                }
            }
        }
    }

    /// "2. Fuglen — Tomigaya — light roast coffee"
    private func line(_ number: Int, _ item: TripImportModel.Item) -> AttributedString {
        var text = AttributedString("\(number). ")
        var name = AttributedString(item.place.name)
        name.font = .subheadline.weight(.black)
        text.append(name)
        for part in [item.candidate?.area ?? "", item.place.note] where !part.isEmpty {
            text.append(AttributedString(" — \(part)"))
        }
        return text
    }
}

/// A list typed or trimmed by hand, one place to a line.
struct TripManualListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: TripImportModel

    var body: some View {
        NavigationStack {
            Form {
                SwiftUI.Section {
                    TextField("City or area (helps match places)", text: $model.city)
                        .accessibilityIdentifier("trip-import-city")
                }
                SwiftUI.Section {
                    TextEditor(text: $model.manualText)
                        .frame(minHeight: 260)
                        .accessibilityIdentifier("trip-import-manual-field")
                } header: {
                    Text("One place per line")
                } footer: {
                    Text("A line such as “Day 2” starts the next day. Only these names are searched on Apple Maps.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Your list")
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Find on map") {
                        model.matchManualList()
                        dismiss()
                    }
                    .disabled(model.manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("trip-import-match")
                }
            }
        }
    }
}
