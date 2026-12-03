#if os(iOS)
import CoreLocation
import LocalJournalCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Whether the welcome pages should open.
@MainActor
enum AppOnboarding {
    /// Under "footprint." so a seeded UI test run starts as a first-time user.
    static let doneKey = "footprint.onboarding.v3.done"

    static var isNeeded: Bool {
        guard #available(iOS 18.0, *),
              !InstalledVisualAcceptanceProbe.isRequested,
              !InstalledBusinessBehaviorProbe.isRequested,
              ProcessInfo.processInfo.environment["LOCALJOURNAL_INSTALLED_PERFORMANCE_PROBE"] != "1"
        else { return false }
        #if UI_TEST_SUPPORT
        guard ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_ONBOARDING"] == "1" else { return false }
        #endif
        // Reading the recorder first lets a seeded run reset its defaults.
        let settings = FootprintRecorder.shared.settings
        // Anyone who has recorded, or answered the earlier pages, is past this.
        let defaults = UserDefaults.standard
        return !defaults.bool(forKey: doneKey)
            && !defaults.bool(forKey: "footprint.onboarding.done")
            && !settings.isOn && settings.since == nil
    }
}

/// First run: what it is, location, photos, and an optional AI key.
@available(iOS 18.0, *)
struct AppOnboardingView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var finish: () -> Void

    private enum Import: Equatable {
        case idle, running, denied
        case done(days: Int, places: Int?, year: String?)
    }

    private static let lastPage = 3

    private var recorder = FootprintRecorder.shared
    @State private var backfill = FootprintPhotoBackfill.shared
    @State private var ai = DiaryAISettings.shared
    @State private var controller = FootprintController()
    @State private var page: Int? = 0
    @State private var drawn = 0.0
    @State private var importState = Import.idle
    @State private var showingImporter = false
    @State private var aiSetup: DiaryAISetupModel?
    @State private var grants = 0
    @State private var pedometer = FootprintSteps.shared
    /// The page left with "Not now", so it is not counted as completed.
    @State private var skippedPage: Int?

    init(finish: @escaping () -> Void) {
        self.finish = finish
    }

    private var current: Int { page ?? 0 }
    private var authorization: CLAuthorizationStatus { recorder.authorization }
    private var isAllowed: Bool { authorization == .authorizedWhenInUse || authorization == .authorizedAlways }
    private var isDenied: Bool { authorization == .denied || authorization == .restricted }

    /// Granted steps, for the success haptic.
    private var progress: Int {
        (isAllowed ? 1 : 0) + (isAllowed && recorder.isPrecise ? 1 : 0) + (authorization == .authorizedAlways ? 1 : 0)
    }

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(0...Self.lastPage, id: \.self) { index in
                    ScrollView {
                        Group {
                            switch index {
                            case 0: valuePage
                            case 1: locationPage
                            case 2: photosPage
                            default: aiPage
                            }
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .containerRelativeFrame(.horizontal)
                    .scrollTransition { content, phase in
                        content
                            .opacity(phase.isIdentity ? 1 : 0.4)
                            .offset(x: phase.value * 40)
                    }
                    .id(index)
                }
            }
            .scrollTargetLayout()
        }
        .sheet(item: $aiSetup) { model in
            DiaryAISetupView(model: model, offersDraft: false) { _ in aiSetup = nil }
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .top) { topBar }
        .safeAreaInset(edge: .bottom) { footer }
        .foregroundStyle(FootprintPalette.ink)
        .tint(FootprintPalette.night)
        .background(Color.white.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: current)
        .sensoryFeedback(.success, trigger: grants)
        .onAppear {
            Analytics.shared.logOncePerSession(.onboardingViewed)
            recorder.prepare()
            controller.attach(model)
        }
        .onChange(of: progress) { old, new in
            if new > old { grants += 1 }
        }
        .onChange(of: current) { old, new in
            if new == old + 1, skippedPage != old {
                Analytics.shared.logOncePerSession(.onboardingStepCompleted(step: AnalyticsOnboardingStep.allCases[old]))
            }
            if current >= 2 { startRecording() }
            // Access already given: there is nothing to ask, so just look.
            if current == 2, importState == .idle, backfill.isEnabled,
               model.mediaLibrary.authorizationState().canRead {
                importPhotos()
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: FootprintScreen.importTypes) { result in
            if case let .success(url) = result {
                controller.attach(model)
                controller.importFile(url)
            }
        }
    }

    private func go(_ target: Int) {
        withAnimation(reduceMotion ? nil : Motion.page) { page = min(max(target, 0), Self.lastPage) }
    }

    /// Once access is granted and the user moves on, recording starts in the
    /// default mode. No further prompt is raised here.
    private func startRecording() {
        guard isAllowed, !recorder.settings.isOn, recorder.settings.since == nil else { return }
        recorder.turnOn(journalRootURL: model.store.rootURL, requestingAccess: false)
    }

    private func complete() {
        startRecording()
        UserDefaults.standard.set(true, forKey: AppOnboarding.doneKey)
        Analytics.shared.log(ai.isEnabled ? .onboardingStepCompleted(step: .ai) : .onboardingSkipped(step: .ai))
        Analytics.shared.log(.onboardingFinished)
        Analytics.shared.releaseHold()
        finish()
    }

    private var topBar: some View {
        HStack {
            Spacer()
            if current < Self.lastPage {
                Button("Not now") {
                    skippedPage = current
                    Analytics.shared.log(.onboardingSkipped(step: AnalyticsOnboardingStep.allCases[current]))
                    go(Self.lastPage)
                }
                    .font(.body)
                    .foregroundStyle(FootprintPalette.secondary)
                    .accessibilityIdentifier("onboarding-skip")
            }
        }
        .padding(.horizontal, 24)
        .frame(height: 44)
        .background(.white)
    }

    // MARK: Pages

    private var valuePage: some View {
        VStack(alignment: .leading, spacing: 20) {
            demoMap
            Text("Live it. Keep it.")
                .font(.largeTitle.weight(.black))
                .accessibilityAddTraits(.isHeader)
            Text("Daypost records where you go, and your own AI can draft a journal entry from each day or turn a travel guide into a trip. Locations stay on this iPhone and in your own iCloud.")
                .font(.body)
                .foregroundStyle(FootprintPalette.secondary)
        }
    }

    /// An illustration, not anyone's data.
    private var demoMap: some View {
        let route = [(0.12, 0.84), (0.2, 0.62), (0.32, 0.47), (0.5, 0.42), (0.56, 0.31), (0.72, 0.22), (0.84, 0.18)]
        return GeometryReader { geometry in
            let points = route.map { CGPoint(x: $0.0 * geometry.size.width, y: $0.1 * geometry.size.height) }
            ZStack {
                Path { path in
                    path.addLines(points)
                }
                .trim(from: 0, to: drawn)
                .stroke(Trail.gradient, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                ForEach(Array([0, 2, 4, 6].enumerated()), id: \.offset) { order, index in
                    Circle()
                        .fill(order == 3 ? FootprintPalette.gold : .white)
                        .overlay(Circle().stroke(order == 3 ? .white : Trail.colors[order], lineWidth: order == 3 ? 3 : 5))
                        .frame(width: 18, height: 18)
                        .position(points[index])
                        .offset(y: drawn > 0 || reduceMotion ? 0 : -26)
                        .opacity(drawn > 0 || reduceMotion ? 1 : 0)
                        .animation(Motion.adapt(Motion.pop.delay(0.25 + Double(order) * 0.4), reduceMotion: reduceMotion), value: drawn)
                }
            }
        }
        .frame(height: 280)
        .background(FootprintPalette.night, in: RoundedRectangle(cornerRadius: 28))
        .accessibilityHidden(true)
        .task(id: current == 0) {
            guard current == 0 else {
                drawn = 0
                return
            }
            if reduceMotion {
                drawn = 1
            } else {
                withAnimation(Motion.drawLong.delay(0.2)) { drawn = 1 }
            }
        }
    }

    private var locationPage: some View {
        var done = [isAllowed, isAllowed && recorder.isPrecise, authorization == .authorizedAlways]
        var steps = [
            ("Allow While Using", "Starts the map and today's route."),
            ("Precise location", "Leave “Precise: On” in the prompt so places aren't kilometres off."),
            ("Change to Always", "Keeps the day complete in your pocket. Daypost rests while you stay put."),
        ]
        if pedometer.isAvailable {
            steps.append(("Motion & Fitness", "Counts your steps beside the day's distance."))
            done.append(pedometer.isAllowed)
        }
        let next = done.firstIndex(of: false)
        return VStack(alignment: .leading, spacing: 22) {
            pageHeading("A FEW IOS QUESTIONS", "Let Daypost follow your day", "iOS asks these itself. Answer them in order and the steps below fill in.")
            VStack(alignment: .leading, spacing: 0) {
                ForEach(steps.indices, id: \.self) { index in
                    step(index, steps[index], done: done[index], isNext: index == next, isLast: index == steps.count - 1)
                }
            }
            .allowsHitTesting(false)
            if isDenied {
                Text("Location access is off. Turn it on in Settings, then come back.")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(FootprintPalette.noteText)
            }
            Text("While Daypost follows a move, iOS may show a blue location indicator. Swiping Daypost away can stop recording until you open it again.")
                .font(.footnote)
                .foregroundStyle(FootprintPalette.secondary)
        }
    }

    /// A read-only progress track: these are not choices.
    private func step(_ index: Int, _ text: (String, String), done: Bool, isNext: Bool, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 4) {
                ZStack {
                    Circle().fill(done ? FootprintPalette.gold : isNext ? FootprintPalette.night : FootprintPalette.card)
                    if done {
                        Image(systemName: "checkmark").font(.subheadline.weight(.black))
                            .foregroundStyle(FootprintPalette.night)
                    } else {
                        Text("\(index + 1)").font(.subheadline.weight(.black))
                            .foregroundStyle(isNext ? .white : Color(white: 0.55))
                    }
                }
                .frame(width: 32, height: 32)
                .animation(Motion.adapt(Motion.pop, reduceMotion: reduceMotion), value: done)
                if !isLast {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(done ? FootprintPalette.gold : FootprintPalette.card)
                        .frame(width: 3)
                        .frame(maxHeight: .infinity)
                        .animation(.easeOut(duration: 0.4), value: done)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(text.0).font(.body.weight(.black))
                    .foregroundStyle(done || isNext ? FootprintPalette.ink : Color(white: 0.55))
                Text(text.1).font(.footnote).foregroundStyle(FootprintPalette.secondary)
            }
            .padding(.top, 4)
            .padding(.bottom, 14)
        }
        .frame(minHeight: 76)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : isNext ? "Next" : "Later")
        .accessibilityIdentifier("onboarding-step-\(index + 1)")
    }

    private var daysFound: Int {
        switch importState {
        case .running: backfill.total > 0 ? backfill.completed : backfill.scanned
        case let .done(days, _, _): days
        default: 0
        }
    }

    private var countLabel: String {
        guard importState == .running else { return "days found in your photos" }
        if backfill.total > 0 { return "of \(backfill.total.formatted()) days placed" }
        return backfill.scanned > 0 ? "photos read" : "Reading photo locations"
    }

    /// Decorative pins that fill in as the count climbs.
    private var pinsShown: Int {
        switch importState {
        case .running: backfill.total > 0 ? 14 * backfill.completed / backfill.total : 0
        case let .done(days, _, _): min(days, 14)
        default: 0
        }
    }

    private var photosPage: some View {
        let spots = [(0.12, 0.18), (0.28, 0.3), (0.38, 0.14), (0.61, 0.38), (0.76, 0.16), (0.88, 0.46), (0.18, 0.58), (0.44, 0.48), (0.56, 0.66), (0.82, 0.68), (0.32, 0.72), (0.67, 0.55), (0.91, 0.28), (0.5, 0.1)]
        return VStack(alignment: .leading, spacing: 18) {
            ZStack(alignment: .bottomLeading) {
                GeometryReader { geometry in
                    ForEach(Array(spots.prefix(pinsShown).enumerated()), id: \.offset) { index, spot in
                        Circle()
                            .fill(.white)
                            .overlay(Circle().stroke(Trail.colors[index % 3], lineWidth: 4))
                            .frame(width: 14, height: 14)
                            .position(x: spot.0 * geometry.size.width, y: spot.1 * geometry.size.height)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .offset(y: -26)))
                    }
                }
                .animation(Motion.adapt(Motion.pop, reduceMotion: reduceMotion), value: pinsShown)
                VStack(alignment: .leading, spacing: 0) {
                    if importState == .running && daysFound == 0 {
                        ProgressView()
                            .tint(.white)
                            .controlSize(.large)
                            .frame(height: 52, alignment: .leading)
                    } else {
                    Text(daysFound, format: .number)
                        .font(.system(size: 44, weight: .black))
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(daysFound)))
                        .animation(Motion.snap, value: daysFound)
                    }
                    Text(countLabel)
                        .font(.footnote.weight(.bold)).opacity(0.7)
                }
                .foregroundStyle(.white)
                .padding(16)
            }
            .frame(height: 250)
            .background(FootprintPalette.night, in: RoundedRectangle(cornerRadius: 28))
            .accessibilityElement(children: .combine)

            switch importState {
            case let .done(days, places, year):
                Text(days == 0 ? "No places found in your photos" : "Your past is on the map")
                    .font(.title.weight(.black))
                    .accessibilityIdentifier("onboarding-photo-note")
                if days > 0 {
                    HStack(spacing: 8) {
                        tile("\(days)", days == 1 ? "day" : "days")
                        tile(places.map { "\($0)" } ?? "…", places == 1 ? "place" : "places")
                        if let year { tile(year, "earliest year") }
                    }
                    .transition(.offset(y: 14).combined(with: .opacity))
                }
                if backfill.isRunning {
                    Text(backfill.total > 0
                        ? "Checking your photos for new days · \(backfill.completed) of \(backfill.total)"
                        : "Checking your photos for new days…")
                        .font(.footnote).monospacedDigit().foregroundStyle(FootprintPalette.secondary)
                }
                if model.mediaLibrary.authorizationState() == .limited {
                    Text("Photos access is limited, so only the chosen photos were read.")
                        .font(.footnote).foregroundStyle(FootprintPalette.secondary)
                }
            case .denied:
                Text("Starting from today").font(.title.weight(.black))
                    .accessibilityIdentifier("onboarding-photo-note")
                Text("Photos stay off. Past days will be empty until you allow it in Settings; new days still record.")
                    .foregroundStyle(FootprintPalette.secondary)
            case .idle, .running:
                Text(importState == .running ? "Placing your photos…" : "Bring in your past")
                    .font(.title.weight(.black))
                Text("Daypost reads only when and where each photo was taken. Nothing is uploaded. New photos keep filling in by themselves.")
                    .foregroundStyle(FootprintPalette.secondary)
                if importState == .running {
                    Text("A large library can take a few minutes. You can continue; this keeps going in the background.")
                        .font(.footnote).foregroundStyle(FootprintPalette.secondary)
                        .accessibilityIdentifier("onboarding-photo-background-note")
                }
            }
            if FootprintWorkouts.shared.isAvailable {
                Button(FootprintWorkouts.shared.isOn ? "Workout routes added from Health" : "Also add workout routes from Health",
                       systemImage: FootprintWorkouts.shared.isOn ? "checkmark.circle.fill" : "figure.run") {
                    Task { await FootprintWorkouts.shared.turnOn(model: model) }
                }
                .font(.subheadline.weight(.bold))
                .disabled(FootprintWorkouts.shared.isOn)
                .accessibilityIdentifier("onboarding-workouts")
            }
            if let progress = controller.progress { ProgressView(progress.title) }
            if let message = controller.message { Text(message).font(.footnote) }
        }
    }

    private func tile(_ value: String, _ title: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.title3.weight(.black)).lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(FootprintPalette.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }

    private var aiPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            pageHeading("OPTIONAL", "Connect AI", "Daypost has no AI of its own. Add your own key from Anthropic, OpenAI, Gemini, OpenRouter or a compatible server; it stays in this iPhone's Keychain.")
            DiaryAIChecklistView(checklist: ai.checklist) { step in
                switch step {
                case .provider: aiSetup = ai.setupModel()
                case .model: aiSetup = ai.setupModel(startingAt: .model)
                case .draft: complete()
                }
            }
            if Analytics.shared.transmits { AnalyticsDisclosure() }
        }
        .sensoryFeedback(.success, trigger: ai.isEnabled) { _, connected in connected }
    }

    private func pageHeading(_ kicker: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(kicker).font(.footnote.weight(.black))
                .foregroundStyle(Color(red: 0.427, green: 0.267, blue: 0.788))
            Text(title).font(.largeTitle.weight(.black)).accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(FootprintPalette.secondary)
        }
        .padding(.top, 4)
    }

    // MARK: Footer

    private struct FooterStep {
        var title: String
        var action: (() -> Void)?
        var secondary: (title: String, action: () -> Void)?
    }

    private var footerStep: FooterStep {
        switch current {
        case 0:
            return FooterStep(title: "Get started", action: { go(1) })
        case 1:
            let next = { go(2) }
            if isDenied {
                return FooterStep(title: "Open Settings", action: openSettings, secondary: ("Continue without location", next))
            }
            if authorization == .notDetermined {
                return FooterStep(title: "Allow location", action: { recorder.requestAuthorization() })
            }
            if !recorder.isPrecise {
                return FooterStep(title: "Turn on Precise", action: { recorder.requestPreciseLocation() }, secondary: ("Continue without Precise", next))
            }
            if authorization == .authorizedWhenInUse {
                return FooterStep(title: "Allow all the time", action: {
                    if !recorder.requestAuthorization() { openSettings() }
                }, secondary: ("Keep While Using only", next))
            }
            if pedometer.canAsk {
                return FooterStep(title: "Count my steps", action: {
                    Task { await pedometer.request() }
                }, secondary: ("Continue without steps", next))
            }
            return FooterStep(title: "Continue", action: next)
        case 2:
            switch importState {
            case .idle:
                return FooterStep(title: "Allow Photos", action: { importPhotos() }, secondary: ("Skip, start from today", { go(3) }))
            case .running:
                // The import keeps going in the background; never trap the user here.
                return FooterStep(title: "Continue", action: { go(3) })
            case .done:
                return FooterStep(title: "Continue", action: { go(3) }, secondary: ("Also import a Takeout or GPX file", { showingImporter = true }))
            case .denied:
                return FooterStep(title: "Continue", action: { go(3) }, secondary: ("Import a Takeout or GPX file", { showingImporter = true }))
            }
        default:
            if ai.isEnabled {
                return FooterStep(title: "Open Journal", action: complete)
            }
            let resume = ai.resumeStep
            return FooterStep(
                title: resume == .model ? "Select a model" : "Add a provider",
                action: { aiSetup = ai.setupModel(startingAt: resume) },
                secondary: ("Skip · drafts stay off", complete)
            )
        }
    }

    /// Dots, button and the secondary slot keep the same places on every page.
    private var footer: some View {
        let step = footerStep
        return VStack(spacing: 14) {
            HStack(spacing: 6) {
                ForEach(0...Self.lastPage, id: \.self) { index in
                    Capsule()
                        .fill(index == current ? FootprintPalette.night : Color(white: 0.84))
                        .frame(width: index == current ? 26 : 8, height: 8)
                }
            }
            .animation(Motion.snap, value: current)
            .accessibilityElement()
            .accessibilityLabel("Page \(current + 1) of \(Self.lastPage + 1)")
            Button {
                step.action?()
            } label: {
                Text(step.title)
                    .font(.body.weight(.black))
                    .contentTransition(.interpolate)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 56)
                    .background {
                        ZStack(alignment: .leading) {
                            FootprintPalette.night
                            if importState == .running, current == 2, backfill.total > 0 {
                                GeometryReader { geometry in
                                    Color.white.opacity(0.18)
                                        .frame(width: geometry.size.width * Double(backfill.completed) / Double(backfill.total))
                                }
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .opacity(step.action == nil && importState != .running ? 0.65 : 1)
            }
            .buttonStyle(.plain)
            .disabled(step.action == nil)
            .animation(Motion.snap, value: step.title)
            .accessibilityIdentifier("onboarding-next")
            ZStack {
                if let secondary = step.secondary {
                    Button(secondary.title, action: secondary.action)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color(red: 0.357, green: 0.204, blue: 0.722))
                        .accessibilityIdentifier("onboarding-secondary")
                }
            }
            .frame(height: 22)
        }
        .padding(.horizontal, 24)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.white)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func importPhotos() {
        if model.mediaLibrary.authorizationState().canRead { importState = .running }
        Task {
            var state = model.mediaLibrary.authorizationState()
            if state == .notDetermined {
                state = await model.mediaLibrary.requestAuthorization(timeoutSeconds: 120)
            }
            guard state.canRead else {
                importState = .denied
                return
            }
            importState = .running
            backfill.isEnabled = true
            // The journal may still be opening on a first run.
            for _ in 0..<60 where !model.canMutateJournal {
                try? await Task.sleep(for: .milliseconds(500))
            }
            let store = FootprintStore(rootURL: model.store.rootURL)
            let today = FootprintCalendar.dayString(for: Date(), in: .current)
            let saved = await Task.detached(priority: .userInitiated) {
                store.dayDates().filter { $0 < today }
            }.value
            if saved.isEmpty {
                await backfill.run(model: model)
                await showTotals(store)
                grants += 1
            } else {
                // Past days are already here: show them now, and look for new
                // photos without holding the page.
                finishImport(days: saved.count, places: nil, year: saved.first.map { String($0.prefix(4)) })
                grants += 1
                await showTotals(store)
                await backfill.run(model: model)
                await showTotals(store)
            }
        }
    }

    private func showTotals(_ store: FootprintStore) async {
        let found = await Task.detached(priority: .userInitiated) {
            FootprintLifetime(store.summaryDays())
        }.value
        finishImport(days: found.days, places: found.places.count, year: found.firstDay.map { String($0.prefix(4)) })
    }

    private func finishImport(days: Int, places: Int?, year: String?) {
        withAnimation(Motion.snap) { importState = .done(days: days, places: places, year: year) }
    }
}
#endif
