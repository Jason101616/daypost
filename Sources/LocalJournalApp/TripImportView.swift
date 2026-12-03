import LocalJournalCore
import PhotosUI
import SwiftUI

/// A guide in, days of a trip out: give it, watch it being read, tick the
/// places, check the route.
struct TripImportView: View {
    @Environment(\.dismiss) private var dismiss
    var onSaved: (String) -> Void
    /// Called when places went to Saved and no trip is to be shown.
    var onKept: () -> Void

    @State private var model: TripImportModel
    @State private var settings = DiaryAISettings.shared
    @State private var network = TripNetwork.shared
    @State private var picks: [PhotosPickerItem] = []
    @State private var connectingAI = false
    @State private var showingRequest = false
    @State private var searching: TripImportModel.Item?
    @State private var isSaving = false

    init(
        target: Trip?, initialText: String?, brief: TripBrief? = nil,
        onKept: @escaping () -> Void = {}, onSaved: @escaping (String) -> Void
    ) {
        self.onKept = onKept
        self.onSaved = onSaved
        _model = State(initialValue: TripImportModel(target: target, initialText: initialText, brief: brief))
    }

    private var heading: String {
        if model.brief != nil { return "Plan with AI" }
        return model.target == nil ? "New trip from a guide" : "Add from a guide"
    }

    /// Where Back from here leaves the flow.
    private var isFirstStep: Bool {
        model.step == .source || (model.brief != nil && model.step == .consent)
    }

    private static let disclaimer = "AI can get places, times and bookings wrong. Check them before you go."

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    content
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            footer
        }
        .background(FootprintPalette.card.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
        .interactiveDismissDisabled(model.step != .source)
        .onDisappear { model.cancel() }
        .onChange(of: picks) { Task { await loadPicks() } }
        .sheet(isPresented: $connectingAI) { TripConnectAISheet() }
        .task {
            if model.brief != nil, model.step == .source { model.findPlaces() }
        }
        .sheet(isPresented: $showingRequest) { requestSheet }
        .sheet(item: $searching) { item in
            TripPlaceSearchView(trip: model.preview, title: "Which place?", initialQuery: item.place.searchQuery) { stop in
                model.use(stop, for: item.id)
            }
            .tripSheetSize()
        }
    }

    private var stepNumber: Int {
        switch model.step {
        case .source, .consent, .manual: 0
        case .working: 1
        case .ticks: 2
        case .route: 3
        }
    }

    private var navigationBar: some View {
        VStack(spacing: 10) {
            HStack {
                Button(isFirstStep ? "Cancel" : "Back") {
                    if isFirstStep || (model.brief != nil && model.step == .working) { dismiss() } else { model.back() }
                }
                .frame(minWidth: 60, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("trip-import-back")
                Spacer()
                Text(heading)
                    .font(.subheadline.weight(.black))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { dismiss() }
                    .frame(minWidth: 60, minHeight: 44, alignment: .trailing)
                    .opacity(model.step == .source ? 0 : 1)
                    .disabled(model.step == .source)
                    .accessibilityHidden(model.step == .source)
            }
            .tint(TripPalette.violet)
            HStack(spacing: 4) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule().fill(index <= stepNumber ? FootprintPalette.night : Color(white: 0.89))
                        .frame(height: 4)
                }
            }
            .animation(Motion.snap, value: stepNumber)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(stepNumber + 1) of 4")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 10)
        .background(.white)
        .overlay(alignment: .bottom) { Color(white: 0.9).frame(height: 1) }
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .source: sourceStep
        case .consent: consentStep
        case .manual: manualStep
        case .working: workingStep
        case .ticks: ticksStep
        case .route: routeStep
        }
    }

    // MARK: Footer

    @ViewBuilder
    private var footer: some View {
        VStack(spacing: 8) {
            switch model.step {
            case .source:
                if model.hasAI {
                    Button(model.brief == nil ? "Find places" : "Try again") { model.findPlaces() }
                        .buttonStyle(FootprintPrimaryButtonStyle())
                        .disabled(!model.hasInput)
                        .accessibilityIdentifier("trip-import-find")
                } else {
                    Button("List places myself") { model.startManualList() }
                        .buttonStyle(FootprintPrimaryButtonStyle())
                        .accessibilityIdentifier("trip-import-manual")
                }
            case .consent:
                Button("Send to \(settings.providerLabel) and find places") { model.agreeAndSend() }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .accessibilityIdentifier("trip-import-consent")
            case .manual:
                Button("Match on Apple Maps") { model.matchManualList() }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .disabled(model.manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("trip-import-match")
            case .working:
                Button("Working…") {}
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .disabled(true)
            case .ticks:
                Button(model.keptCount == 1 ? "Add to plan · 1 place" : "Add to plan · \(model.keptCount) places") {
                    model.buildRoute()
                }
                .buttonStyle(FootprintPrimaryButtonStyle())
                .disabled(model.keptCount == 0)
                .accessibilityIdentifier("trip-import-build")
                HStack(spacing: 8) {
                    Button("To Ideas") { Task { await saveToPlan() } }
                        .buttonStyle(TripOutlineButtonStyle())
                        .accessibilityIdentifier("trip-import-pool")
                    Button("Save places") { Task { await savePlaces() } }
                        .buttonStyle(TripOutlineButtonStyle())
                        .accessibilityIdentifier("trip-import-save-places")
                }
                .disabled(model.keptCount == 0 || isSaving)
            case .route:
                Button(model.target == nil ? "Save trip" : "Add to trip") { Task { await save() } }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .disabled(isSaving)
                    .accessibilityIdentifier("trip-import-save")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        if let id = await model.save() {
            dismiss()
            onSaved(id)
        }
    }

    private func saveToPlan() async {
        isSaving = true
        defer { isSaving = false }
        if let id = await model.saveToPlan() {
            dismiss()
            onSaved(id)
        }
    }

    private func savePlaces() async {
        isSaving = true
        defer { isSaving = false }
        if await model.saveToSavedPlaces() {
            dismiss()
            onKept()
        }
    }

    // MARK: Source

    @ViewBuilder
    private var sourceStep: some View {
        if let brief = model.brief {
            if let problem = model.problem { problemNotice(problem) }
            Text("\(brief.city) · \(brief.dayCount == 1 ? "1 day" : "\(brief.dayCount) days")")
                .font(.title2.weight(.black))
        } else {
            guideSource
        }
    }

    @ViewBuilder
    private var guideSource: some View {
        SlidingSegments(
            items: TripImportModel.Source.allCases.map { ($0, $0.title, "trip-import-\($0.rawValue)") },
            selection: model.source
        ) { model.show($0) }

        if let problem = model.problem { problemNotice(problem) }
        if network.isOffline, model.problem != .offline { problemNotice(.offline) }

        switch model.source {
        case .link: linkCard
        case .screenshots: screenshotCard
        case .text: textCard
        }

        card {
            label("Destination")
            TextField("City or area (helps match places)", text: $model.city)
                .textFieldStyle(.plain)
                .frame(minHeight: 36)
                .accessibilityIdentifier("trip-import-city")
        }

        if model.hasAI {
            card {
                label("What happens")
                Text(whatHappens)
                    .font(.footnote)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Preview exactly what is sent") { showingRequest = true }
                    .font(.footnote.weight(.bold))
                    .tint(TripPalette.violet)
                    .accessibilityIdentifier("trip-import-preview")
            }
        } else {
            TripNotice(
                symbol: "sparkle", title: "Trip import uses your own AI",
                message: "Connect an Anthropic or OpenAI key to pick places out of a guide. Or list the places yourself; Apple Maps still finds them.",
                identifier: "trip-import-no-ai"
            ) {
                Button("Connect AI account") { connectingAI = true }
                    .buttonStyle(TripPillButtonStyle())
                    .accessibilityIdentifier("trip-import-connect")
            }
        }
    }

    private var whatHappens: String {
        let read = switch model.source {
        case .link: "1. This device opens the page without signing in and reads its text."
        case .screenshots: "1. This device reads the words in your screenshots. The pictures are not sent. Booking screenshots become flights, trains and stays; any names or codes in them are part of the text."
        case .text: "1. The text stays here until you agree to send it."
        }
        return """
        \(read)
        2. The text goes to your \(settings.providerLabel) account to pick out places, days and times. Your provider bills you. Your journal and location are not sent.
        3. Each place is looked up on Apple Maps. You choose which to keep.
        """
    }

    private var linkCard: some View {
        card {
            label("Link to a guide")
            TextField("https://…", text: $model.linkText, axis: .vertical)
                .lineLimit(1...4)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .accessibilityIdentifier("trip-import-link-field")
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in model.linkText = text }
            }
            .tint(FootprintPalette.night)
            Text("Many posts need a login. Screenshots always work.")
                .font(.caption)
                .foregroundStyle(FootprintPalette.secondary)
        }
    }

    private var screenshotCard: some View {
        card {
            label("Screenshots of the guide")
            if !model.screenshots.isEmpty {
                Text(model.screenshots.count == 1 ? "1 screenshot chosen" : "\(model.screenshots.count) screenshots chosen")
                    .font(.subheadline.weight(.bold))
                    .accessibilityIdentifier("trip-import-screenshot-count")
            }
            PhotosPicker(
                selection: $picks, maxSelectionCount: TripImportModel.maxScreenshots, selectionBehavior: .ordered, matching: .images
            ) {
                Label(model.screenshots.isEmpty ? "Choose screenshots" : "Change screenshots", systemImage: "photo.on.rectangle")
                    .font(.body.weight(.bold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .overlay(Capsule().stroke(Color(white: 0.84)))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trip-import-pick")
            Text("Up to \(TripImportModel.maxScreenshots), including flight, train and hotel bookings. Text is recognised on this device, in Chinese, Japanese, Korean and English.")
                .font(.caption)
                .foregroundStyle(FootprintPalette.secondary)
        }
    }

    private var textCard: some View {
        card {
            label("The guide's text")
            TextEditor(text: $model.pastedText)
                .font(.subheadline)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 150)
                .padding(6)
                .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityIdentifier("trip-import-text-field")
            PasteButton(payloadType: String.self) { strings in
                guard let text = strings.first else { return }
                Task { @MainActor in model.pastedText = text }
            }
            .tint(FootprintPalette.night)
        }
    }

    private func loadPicks() async {
        var images: [Data] = []
        for pick in picks {
            if let data = try? await pick.loadTransferable(type: Data.self) { images.append(data) }
        }
        model.screenshots = images
        model.show(.screenshots)
    }

    @ViewBuilder
    private func problemNotice(_ problem: TripImportModel.Problem) -> some View {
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
                    Button("Use screenshots") { model.show(.screenshots) }
                        .buttonStyle(TripPillButtonStyle())
                        .accessibilityIdentifier("trip-import-use-screenshots")
                    Button("Paste text") { model.show(.text) }
                        .buttonStyle(TripPillButtonStyle(filled: false))
                        .accessibilityIdentifier("trip-import-use-text")
                }
            }
        case .offline:
            TripNotice(
                symbol: "wifi.slash", title: "You’re offline",
                message: "Reading links, picking places and Apple Maps wait until you’re back online. Saved trips stay readable and recording carries on.",
                tone: .plain, identifier: "trip-offline"
            ) { EmptyView() }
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

    // MARK: Consent, manual, working

    @ViewBuilder
    private var consentStep: some View {
        Text("Before the first send").font(.title2.weight(.black))
            .accessibilityIdentifier("trip-import-consent-title")
        Text("This text goes to your \(settings.providerLabel) account (model \(settings.model)), under your key. Nothing else is sent: no pictures, no journal entries, no location. Daypost has no server and keeps no copy of the request.")
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
        if let request = model.request { requestCard(request) }
    }

    private func requestCard(_ request: TripExtractionRequest) -> some View {
        card {
            label("Exactly what is sent · about \(request.estimatedTokens) tokens")
            if request.isShortened {
                Text("The guide is long, so only the first \(TripExtractionRequest.maxCharacters) characters are sent.")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(FootprintPalette.noteText)
            }
            Text(request.system + "\n\n" + request.user)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .accessibilityIdentifier("trip-import-request")
        }
    }

    private var requestSheet: some View {
        NavigationStack {
            ScrollView {
                if let preview = previewRequest {
                    requestCard(preview).padding()
                } else {
                    Text("Add the guide's text first. Links and screenshots show their text before anything is sent.")
                        .padding()
                }
            }
            .background(FootprintPalette.card)
            .navigationTitle("What is sent")
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { showingRequest = false } }
            }
        }
        .tripSheetSize()
    }

    private var previewRequest: TripExtractionRequest? {
        guard model.source == .text else { return nil }
        return try? TripExtractionRequest.build(
            guide: model.pastedText, city: model.city, language: Locale.preferredLanguages.first ?? "en"
        )
    }

    @ViewBuilder
    private var manualStep: some View {
        if let problem = model.problem { problemNotice(problem) }
        Text("One place per line").font(.title2.weight(.black))
        Text("Cut the text down to the places you want. A line such as “Day 2” starts the next day. Only these names are searched on Apple Maps.")
            .font(.subheadline)
            .foregroundStyle(FootprintPalette.secondary)
        TextEditor(text: $model.manualText)
            .font(.subheadline)
            .scrollContentBackground(.hidden)
            .frame(minHeight: 320)
            .padding(8)
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("trip-import-manual-field")
    }

    private var workingTitle: String {
        if model.brief != nil { return "Planning your trip…" }
        return switch model.source {
        case .link: "Reading the link…"
        case .screenshots: "Reading the screenshots…"
        case .text: "Reading the text…"
        }
    }

    private var workingStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(workingTitle).font(.title.weight(.black))
            ForEach(model.jobs) { job in
                HStack(spacing: 12) {
                    ZStack {
                        switch job.state {
                        case .done:
                            Circle().fill(FootprintPalette.gold)
                            Image(systemName: "checkmark").font(.caption.weight(.black))
                                .foregroundStyle(FootprintPalette.night)
                        case .running:
                            ProgressView().controlSize(.small)
                        case .waiting:
                            Circle().stroke(Color(white: 0.89), lineWidth: 2)
                        }
                    }
                    .frame(width: 26, height: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(job.title).font(.body.weight(.black))
                            .foregroundStyle(job.state == .waiting ? Color(white: 0.56) : FootprintPalette.ink)
                        Text(job.place).font(.caption).foregroundStyle(Color(white: 0.5))
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.top, 16)
        .animation(Motion.pop, value: model.jobs)
    }

    // MARK: Ticks

    @ViewBuilder
    private var ticksStep: some View {
        let days = model.days.count == 1 ? "1 day" : "\(model.days.count) days"
        Text("Found \(model.placeCount) places over \(days). Untick anything you’ll skip.")
            .font(.subheadline)
            .accessibilityIdentifier("trip-import-found")
        Text(Self.disclaimer)
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
        HStack {
            Text("\(model.keptCount) of \(model.placeCount) selected")
                .font(.footnote.weight(.black))
                .accessibilityIdentifier("trip-import-count")
            Spacer()
            Button(model.allSelected ? "Deselect all" : "Select all") {
                withAnimation(Motion.snap) { model.selectAll(!model.allSelected) }
            }
            .font(.footnote.weight(.black))
            .tint(TripPalette.violet)
            .frame(minHeight: 32)
            .accessibilityIdentifier("trip-import-select-all")
        }
        if let target = model.target {
            card {
                Picker("First of these goes on", selection: $model.startDay) {
                    ForEach(0..<min(target.days.count + 1, Trip.maxDays), id: \.self) { index in
                        Text(index < target.days.count ? target.dayLabel(index) : "A new day").tag(index)
                    }
                }
                if model.days.count > 1 { Toggle("Put them all on that day", isOn: $model.isOneDay) }
            }
        } else {
            card {
                label("Trip name")
                TextField("Trip name", text: $model.title)
                    .accessibilityIdentifier("trip-import-title")
            }
        }
        ForEach(Array(model.days.enumerated()), id: \.element.id) { index, day in
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Circle().fill(TripPalette.color(day: (model.target == nil ? 0 : model.startDay) + index))
                        .frame(width: 10, height: 10)
                    Text(day.title.isEmpty ? "Day \(index + 1)" : "Day \(index + 1) · \(day.title)")
                        .font(.subheadline.weight(.black))
                    Spacer()
                }
                .padding(14)
                Divider()
                ForEach(day.items) { item in
                    tickRow(item)
                    Divider().padding(.leading, 50)
                }
            }
            .background(.white, in: RoundedRectangle(cornerRadius: 18))
        }
    }

    private func tickRow(_ item: TripImportModel.Item) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(Motion.pop) { model.toggle(item.id) }
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7)
                            .fill(item.isOn ? FootprintPalette.night : .white)
                        RoundedRectangle(cornerRadius: 7)
                            .stroke(item.isOn ? FootprintPalette.night : Color(red: 0.79, green: 0.80, blue: 0.86), lineWidth: 2)
                        Image(systemName: "checkmark").font(.caption.weight(.black))
                            .foregroundStyle(.white)
                            .opacity(item.isOn ? 1 : 0)
                    }
                    .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.stop.title)
                            .font(.subheadline.weight(.black))
                            .strikethrough(!item.isOn)
                            .foregroundStyle(item.isOn ? FootprintPalette.ink : Color(white: 0.56))
                        let detail = detail(item)
                        if !detail.isEmpty {
                            Text(detail).font(.caption).foregroundStyle(FootprintPalette.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 56)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("trip-import-tick")
            .accessibilityLabel(item.place.name)
            .accessibilityValue(item.isOn ? "Ticked" : "Not ticked")
            .accessibilityAddTraits(item.isOn ? .isSelected : [])
            matchMenu(item)
        }
        .padding(.horizontal, 14)
        .sensoryFeedback(.selection, trigger: item.isOn)
    }

    private func detail(_ item: TripImportModel.Item) -> String {
        var parts = [item.stop.scheduleLine]
        if let candidate = item.candidate, candidate.name != item.place.name { parts.append(candidate.name) }
        if item.match.doubt != nil, let address = item.candidate?.address { parts.append(address) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func matchMenu(_ item: TripImportModel.Item) -> some View {
        Menu {
            ForEach(Array(item.match.candidates.prefix(5).enumerated()), id: \.offset) { index, candidate in
                Button {
                    model.choose(index, for: item.id)
                } label: {
                    let text = [candidate.name, candidate.address ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
                    if item.chosen == index { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
            Button("Replace place…", systemImage: "magnifyingglass") { searching = item }
            if item.candidate != nil {
                Button("Keep without a map location") { model.choose(nil, for: item.id) }
            }
        } label: {
            if let badge = item.badge {
                Text(badge)
                    .font(.caption2.weight(.black))
                    .foregroundStyle(FootprintPalette.noteText)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 8))
            } else {
                Image(systemName: "mappin.and.ellipse")
                    .foregroundStyle(Color(white: 0.6))
                    .frame(width: 32, height: 32)
            }
        }
        .accessibilityLabel("Map match for \(item.place.name)\(item.badge.map { ", \($0)" } ?? "")")
        .accessibilityIdentifier(item.badge == nil ? "trip-import-match-menu" : "trip-import-badge")
    }

    // MARK: Route

    @ViewBuilder
    private var routeStep: some View {
        let trip = model.preview
        Text(Self.disclaimer)
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
        TripMapView(trip: trip, day: nil, interactive: false)
            .frame(height: 320)
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .task { await TripRouteStore.shared.fetch(trip) }
        let legs = TripRouteStore.shared.legs(of: trip)
        HStack(spacing: 8) {
            stat("\(model.keptCount)", model.keptCount == 1 ? "place added" : "places added")
            stat("\(trip.days.count)", trip.days.count == 1 ? "day" : "days")
            stat(legs.isEmpty ? "—" : FootprintFormat.distance(legs.reduce(0) { $0 + $1.meters }), "between stops")
        }
        Text(legs.isEmpty
             ? "A route appears once a day has two places on the map."
             : legs.allSatisfy(\.isRouted)
             ? "Legs follow Apple Maps directions: walking when stops are close, driving otherwise."
             : "Dashed legs are straight lines until Apple Maps directions arrive.")
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
        if let error = TripLibrary.shared.errorMessage {
            Text(error).font(.footnote).foregroundStyle(.red)
        }
    }

    private func stat(_ value: String, _ name: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.black)).lineLimit(1).minimumScaleFactor(0.6)
            Text(name).font(.caption).foregroundStyle(FootprintPalette.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    // MARK: Pieces

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white, in: RoundedRectangle(cornerRadius: 18))
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.footnote.weight(.black)).foregroundStyle(FootprintPalette.secondary)
    }
}
