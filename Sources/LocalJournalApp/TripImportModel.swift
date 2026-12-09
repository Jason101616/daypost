import Foundation
import ImageIO
import LocalJournalCore
import Observation
import Vision

/// Reads the words in screenshots on this device. The pictures go nowhere.
enum TripScreenshotReader {
    static func text(in images: [Data]) async throws -> String {
        var pages: [String] = []
        for data in images {
            try Task.checkCancellation()
            let page = try await Task.detached(priority: .userInitiated) { try recognize(data) }.value
            if !page.isEmpty { pages.append(page) }
        }
        return pages.joined(separator: "\n\n")
    }

    private static func recognize(_ data: Data) throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return "" }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init) ?? .up
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "ja-JP", "ko-KR", "en-US"]
        try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}

/// One guide on its way to becoming days of a trip. Nothing is saved until
/// the last step.
@MainActor
@Observable
final class TripImportModel: Identifiable {
    enum Source: String, CaseIterable, Hashable {
        case link, screenshots, text

        var title: String {
            switch self {
            case .link: "Link"
            case .screenshots: "Screenshots"
            case .text: "Text"
            }
        }
    }

    enum Step: Equatable {
        case source, consent, manual, working, ticks
    }

    enum Problem: Equatable {
        case notALink
        case linkBlocked
        case linkHasNoText
        case offline
        case noWordsInScreenshots
        case failed(String)
    }

    struct Job: Identifiable, Equatable {
        enum State: Equatable { case waiting, running, done }
        var id: Int
        var title: String
        var place: String
        var state = State.waiting
    }

    struct Item: Identifiable {
        let id = UUID()
        var place: TripExtraction.Place
        var match: TripPlaceMatch
        /// Index into the match's candidates; nil keeps the place off the map.
        var chosen: Int?
        var isOn: Bool
        /// The user picked or searched, so the doubt is settled.
        var isSettled = false
        /// Where a booked journey ends.
        var end: TripPlaceCandidate?
        /// The trip already holds this place.
        var isAdded = false
        var sourceURL: String?

        var candidate: TripPlaceCandidate? {
            chosen.flatMap { match.candidates.indices.contains($0) ? match.candidates[$0] : nil }
        }

        var badge: String? {
            if isAdded { return "Added" }
            if isSettled { return nil }
            return switch match.doubt {
            case .none: nil
            case let .several(count): "\(count) matches"
            case .unsure: "Check match"
            case .notFound: "Not on map"
            }
        }

        var stop: TripStop {
            TripStop(
                name: place.name, coordinate: candidate?.coordinate,
                mapItemIdentifier: candidate?.mapItemIdentifier, address: candidate?.address,
                notes: place.note, time: place.time, durationMinutes: place.durationMinutes,
                kind: place.kind == .place ? nil : place.kind,
                transportMode: place.transportMode,
                endName: place.destination.isEmpty ? nil : place.destination,
                endCoordinate: end?.coordinate,
                endTime: place.endTime.isEmpty ? nil : place.endTime,
                reference: place.reference.isEmpty ? nil : place.reference,
                nights: place.nights, sourceURL: sourceURL,
                area: candidate?.area,
                category: place.kind == .stay ? .stay : candidate?.category
            )
        }
    }

    struct Day: Identifiable {
        let id = UUID()
        var title: String
        var items: [Item]
    }

    var source = Source.screenshots
    var linkText = ""
    var pastedText = ""
    var screenshots: [Data] = []
    var city: String
    var title = ""
    var startDay = 0
    private(set) var startDate: String?
    @ObservationIgnored private var sourceURL: String?
    var days: [Day] = []
    private(set) var step = Step.source
    private(set) var problem: Problem?
    private(set) var jobs: [Job] = []
    /// What would be sent, once the guide's text is in hand.
    private(set) var request: TripExtractionRequest?
    var manualText = ""
    private(set) var cityCenter: FootprintCoordinate?

    /// Set when AI plans a new trip instead of reading a guide.
    let brief: TripBrief?
    /// Set when this asks about the target trip.
    let question: String?
    private(set) var reply = ""
    private(set) var seconds: Int?
    @ObservationIgnored private var started = Date()
    static let maxScreenshots = 6
    let target: Trip?
    @ObservationIgnored private var task: Task<Void, Never>?
    private var settings: DiaryAISettings { .shared }

    init(target: Trip?, initialText: String?, brief: TripBrief? = nil, question: String? = nil) {
        self.target = target
        self.brief = brief
        self.question = question
        city = brief?.city ?? target?.city ?? ""
        title = brief?.title ?? ""
        cityCenter = target?.cityCoordinate
        if let initialText = initialText?.trimmingCharacters(in: .whitespacesAndNewlines), !initialText.isEmpty {
            if TripLinkReader.link(in: initialText) != nil {
                source = .link
                linkText = initialText
            } else {
                source = .text
                pastedText = initialText
            }
        }
    }

    var hasAI: Bool {
        #if UI_TEST_SUPPORT
        if TripTestStubs.reply != nil { return true }
        #endif
        return settings.isEnabled
    }

    var hasInput: Bool {
        if brief != nil || question != nil { return true }
        return switch source {
        case .link: !linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .screenshots: !screenshots.isEmpty
        case .text: !pastedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    var placeCount: Int { days.reduce(0) { $0 + $1.items.count } }
    var keptCount: Int { days.reduce(0) { $0 + $1.items.filter(\.isOn).count } }
    var allSelected: Bool { placeCount > 0 && keptCount == placeCount }

    func selectAll(_ on: Bool) {
        for day in days.indices {
            for index in days[day].items.indices { days[day].items[index].isOn = on }
        }
    }

    func show(_ source: Source) {
        self.source = source
        problem = nil
    }

    func back() {
        task?.cancel()
        problem = nil
        step = .source
    }

    func cancel() { task?.cancel() }

    // MARK: Reading

    /// Reads the guide, then asks before the first send to a provider.
    func findPlaces() {
        if purpose == .importGuide { Analytics.shared.log(.tripImportStarted(kind: AnalyticsTripImportKind(source))) }
        started = Date()
        run { [self] in
            let language = Locale.preferredLanguages.first ?? "en"
            let request: TripExtractionRequest
            if let question, let target {
                request = try TripExtractionRequest.ask(question, about: target, language: language)
                jobs = aiJobs
                step = .working
            } else if let brief {
                request = try TripExtractionRequest.plan(
                    city: brief.city, days: brief.dayCount, preferences: brief.wishes, language: language
                )
                jobs = aiJobs
                step = .working
            } else {
                let text = try await gather(jobsAfter: aiJobs.map { ($0.title, $0.place) })
                request = try TripExtractionRequest.build(guide: text, city: city, language: language)
            }
            self.request = request
            if needsConsent {
                step = .consent
            } else {
                try await extract(request)
            }
        }
    }

    private var purpose: TripAIPurpose {
        if question != nil { return .ask }
        return brief == nil ? .importGuide : .plan
    }

    private var aiJobs: [Job] {
        let account = "your \(settings.providerLabel) account"
        return [
            Job(id: 0, title: aiJobTitle, place: account),
            Job(id: 1, title: "Match them on Apple Maps", place: "Apple"),
        ]
    }

    private var aiJobTitle: String {
        switch purpose {
        case .importGuide: "Pick out places, days and bookings"
        case .plan: "Plan the days"
        case .ask: "Answer from the plan"
        }
    }

    // MARK: Words for the conversation

    /// What was sent, as the sender's side of the conversation.
    var userText: String {
        if let question { return question }
        if let brief {
            let days = brief.dayCount == 1 ? "1 day" : "\(brief.dayCount) days"
            return (["Plan \(days) in \(brief.city)"] + brief.wishes).joined(separator: " · ")
        }
        switch source {
        case .link: return "Pick out the places\n\(linkText.trimmingCharacters(in: .whitespacesAndNewlines))"
        case .screenshots where screenshots.isEmpty: return "List places myself"
        case .screenshots:
            return "Pick out the places from \(screenshots.count == 1 ? "1 screenshot" : "\(screenshots.count) screenshots")"
        case .text: return "Pick out the places\n\(pastedText.prefix(240))"
        }
    }

    var sourceSymbol: String {
        if question != nil { return "sparkles" }
        if brief != nil { return "wand.and.stars" }
        return switch source {
        case .link: "link"
        case .screenshots: "photo.on.rectangle"
        case .text: "text.alignleft"
        }
    }

    var sourceLine: String {
        if question != nil { return "Suggested by AI" }
        if brief != nil { return "Planned by AI" }
        return switch source {
        case .link: TripLinkReader.link(in: linkText)?.host() ?? "From a link"
        case .screenshots: screenshots.isEmpty ? "Your list" : "From screenshots"
        case .text: "From text"
        }
    }

    var cardTitle: String { title.isEmpty ? sourceLine : title }

    var workingTitle: String {
        if question != nil { return "Thinking about your plan…" }
        if brief != nil { return "Planning your trip…" }
        return switch source {
        case .link: "Reading the link…"
        case .screenshots: "Reading the screenshots…"
        case .text: "Reading the text…"
        }
    }

    var doneTitle: String {
        seconds.map { $0 < 1 ? "Done" : "Done in \($0) s" } ?? "Done"
    }

    /// For the note shown before a first send.
    var neverSent: String {
        question == nil
            ? "no pictures, no journal entries, no location"
            : "no coordinates, addresses, notes, booking numbers, journal entries or location"
    }

    private var needsConsent: Bool {
        #if UI_TEST_SUPPORT
        if TripTestStubs.reply != nil, ProcessInfo.processInfo.environment["LOCALJOURNAL_UI_TEST_TRIP_CONSENT"] != "1" {
            return false
        }
        if TripTestStubs.reply != nil { return true }
        #endif
        return !settings.hasConsented(to: purpose)
    }

    func agreeAndSend() {
        guard let request else { return }
        settings.recordConsent(to: purpose)
        started = Date()
        run { [self] in
            jobs = aiJobs
            step = .working
            try await extract(request)
        }
    }

    /// Without AI: the guide's text, to be cut down to one place per line.
    func startManualList() {
        Analytics.shared.log(.tripImportStarted(kind: AnalyticsTripImportKind(source)))
        started = Date()
        run { [self] in
            manualText = hasInput ? try await gather(jobsAfter: []) : ""
            step = .manual
        }
    }

    func matchManualList() {
        run { [self] in
            let extraction = try TripExtraction.fromList(manualText)
            jobs = [Job(id: 0, title: "Match them on Apple Maps", place: "Apple")]
            step = .working
            try await match(extraction, job: 0)
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        task?.cancel()
        problem = nil
        let from = step == .working ? .source : step
        task = Task {
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                problem = Self.problem(for: error)
                Analytics.shared.log(.tripImportFailed(reasonClass: Self.failureClass(error)))
                step = from == .manual ? .manual : .source
            }
        }
    }

    private static func problem(for error: Error) -> Problem {
        switch error {
        case let error as TripLinkError:
            switch error {
            case .notALink: .notALink
            case .blocked: .linkBlocked
            case .noText: .linkHasNoText
            case .offline: .offline
            case .failed: .failed("The page did not load. Check the link, or share screenshots of it instead.")
            }
        case let error as Problems:
            error.problem
        case DiaryDraftError.refused:
            .failed("The model declined to read this text.")
        case DiaryDraftError.network:
            TripNetwork.shared.isOffline ? .offline : .failed((error as? LocalizedError)?.errorDescription ?? "Could not reach the provider.")
        default:
            .failed((error as? LocalizedError)?.errorDescription ?? "The import did not finish. Try again.")
        }
    }

    private static func failureClass(_ error: any Error) -> AnalyticsTripImportFailure {
        switch (error as? Problems)?.problem {
        case .offline: .offline
        case .noWordsInScreenshots: .noText
        default: AnalyticsTripImportFailure(error)
        }
    }

    private struct Problems: Error {
        var problem: Problem
    }

    private func gather(jobsAfter: [(String, String)]) async throws -> String {
        var first: (String, String)
        switch source {
        case .link: first = ("Open the page", "on this iPhone")
        case .screenshots:
            let count = screenshots.count == 1 ? "1 screenshot" : "\(screenshots.count) screenshots"
            first = ("Read \(count)", "on-device text recognition")
        case .text: first = ("Take your text", "on this iPhone")
        }
        #if os(macOS)
        first.1 = first.1.replacingOccurrences(of: "iPhone", with: "Mac")
        #endif
        sourceURL = nil
        jobs = ([first] + jobsAfter).enumerated().map { Job(id: $0.offset, title: $0.element.0, place: $0.element.1) }
        step = .working
        mark(0, .running)
        let text: String
        switch source {
        case .link:
            guard let url = TripLinkReader.link(in: linkText) else { throw TripLinkError.notALink }
            sourceURL = url.absoluteString
            if TripNetwork.shared.isOffline { throw TripLinkError.offline }
            let page = try await TripLinkReader().read(url)
            text = [page.title, page.text].filter { !$0.isEmpty }.joined(separator: "\n")
        case .screenshots:
            text = try await TripScreenshotReader.text(in: screenshots)
            if text.isEmpty { throw Problems(problem: .noWordsInScreenshots) }
        case .text:
            text = pastedText
        }
        try Task.checkCancellation()
        mark(0, .done)
        return text
    }

    private func mark(_ id: Int, _ state: Job.State) {
        if jobs.indices.contains(id) { jobs[id].state = state }
    }

    private func extract(_ request: TripExtractionRequest) async throws {
        step = .working
        let job = jobs.count - 2
        if job > 0 { mark(job - 1, .done) }
        mark(job, .running)
        let extraction = try await reply(to: request)
        try Task.checkCancellation()
        jobs[job].title = question != nil ? "Answered"
            : "Found \(extraction.placeCount == 1 ? "1 place" : "\(extraction.placeCount) places")"
        mark(job, .done)
        try await match(extraction, job: job + 1)
    }

    private func reply(to request: TripExtractionRequest) async throws -> TripExtraction {
        #if UI_TEST_SUPPORT
        if let stubbed = TripTestStubs.reply { return try TripExtraction.parse(stubbed) }
        #endif
        if TripNetwork.shared.isOffline { throw Problems(problem: .offline) }
        return try await DiaryDraftService().extractPlaces(
            request, provider: settings.provider, baseURL: settings.baseURL, apiFormat: settings.apiFormat,
            model: settings.model, apiKey: settings.activeKey ?? "",
            fallbacks: settings.fallbackRoutes(for: purpose)
        )
    }

    private func match(_ read: TripExtraction, job: Int) async throws {
        mark(job, .running)
        reply = read.reply
        if city.trimmingCharacters(in: .whitespaces).isEmpty { city = read.city }
        if cityCenter == nil || city != target?.city { cityCenter = await TripPlaceSearch.cityCenter(city) }
        // Dated bookings go onto their own days.
        startDate = brief?.startDate ?? target?.startDate ?? (target == nil ? read.earliestDate : nil)
        let extraction = read.earliestDate != nil ? startDate.map(read.arranged) ?? read : read
        let total = extraction.placeCount
        let held = target.map { $0.stops + $0.toPlan } ?? []
        var done = 0
        var matched = 0
        var result: [Day] = []
        for day in extraction.days {
            var items: [Item] = []
            for place in day.places {
                try Task.checkCancellation()
                let isJourney = place.kind == .transport
                // A journey's ends may be far from the destination.
                let found = try await lookUp(place, near: isJourney ? nil : cityCenter)
                var item = Item(place: place, match: found, chosen: found.best == nil ? nil : 0, isOn: found.best != nil)
                if isJourney, !place.destination.isEmpty {
                    item.end = try await lookUp(TripExtraction.Place(name: place.destination), near: nil).best
                }
                item.sourceURL = sourceURL
                item.isAdded = held.contains { $0.isSamePlace(as: item.stop) }
                if item.isAdded { item.isOn = false }
                if found.best != nil { matched += 1 }
                items.append(item)
                done += 1
                if jobs.indices.contains(job) { jobs[job].title = "Matching \(done) of \(total) on Apple Maps" }
            }
            result.append(Day(title: day.title, items: items))
        }
        if jobs.indices.contains(job) { jobs[job].title = "Matched \(matched) of \(total) on Apple Maps" }
        mark(job, .done)
        days = result
        if title.isEmpty {
            // A guide with days keeps its own name; a list of spots is named
            // after where they are.
            title = result.count > 1 && !read.title.isEmpty
                ? read.title
                : Trip.title(
                    areas: result.flatMap(\.items).compactMap { $0.candidate?.area },
                    fallback: city.isEmpty ? read.title : city
                )
        }
        seconds = Int(Date().timeIntervalSince(started))
        step = .ticks
        if purpose == .importGuide { Analytics.shared.log(.tripImportSucceeded(kind: AnalyticsTripImportKind(source))) }
    }

    private func lookUp(
        _ place: TripExtraction.Place, near center: FootprintCoordinate?
    ) async throws -> TripPlaceMatch {
        do {
            return try await TripPlaceSearch.match(place, city: place.kind == .transport ? "" : city, near: center)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if TripNetwork.shared.isOffline { throw Problems(problem: .offline) }
            return TripPlaceMatch(candidates: [], doubt: .notFound)
        }
    }

    // MARK: Choosing

    func toggle(_ id: UUID) {
        change(id) { $0.isOn.toggle() }
    }

    func choose(_ index: Int?, for id: UUID) {
        change(id) {
            $0.chosen = index
            $0.isSettled = true
            $0.isOn = true
        }
    }

    /// A place the user found by searching takes the front of the list.
    func use(_ stop: TripStop, for id: UUID) {
        change(id) { item in
            guard let coordinate = stop.coordinate else {
                item.chosen = nil
                item.isSettled = true
                return
            }
            item.match.candidates.insert(TripPlaceCandidate(
                name: stop.name, address: stop.address, coordinate: coordinate,
                mapItemIdentifier: stop.mapItemIdentifier, area: stop.area, category: stop.category
            ), at: 0)
            item.chosen = 0
            item.isSettled = true
            item.isOn = true
        }
    }

    private func change(_ id: UUID, _ edit: (inout Item) -> Void) {
        for day in days.indices {
            if let index = days[day].items.firstIndex(where: { $0.id == id }) {
                edit(&days[day].items[index])
            }
        }
    }

    /// For adding a single suggestion.
    func keepOnly(_ id: UUID) {
        selectAll(false)
        toggle(id)
    }

    private var chosenStops: [TripStop] { days.flatMap { $0.items.filter(\.isOn).map(\.stop) } }

    /// The ticked places as days. Days left without any are dropped unless
    /// dates hold them in place.
    private var chosenDays: [TripDay] {
        let all = days.map { TripDay(title: $0.title, stops: $0.items.filter(\.isOn).map(\.stop)) }
        return startDate == nil ? all.filter { !$0.stops.isEmpty } : all
    }

    private var tripName: String {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? (city.isEmpty ? "New trip" : city) : name
    }

    private func emptyTrip(dayCount: Int) -> Trip {
        Trip(
            title: tripName, city: city, cityCoordinate: cityCenter, startDate: startDate,
            days: (0..<min(max(0, dayCount), Trip.maxDays)).map { _ in TripDay() }
        )
    }

    /// A plan made by AI, dated bookings or a guide of several days arrive on
    /// days; a list of spots arrives as ideas.
    private var keepsDays: Bool { brief != nil || startDate != nil || days.count > 1 }

    var preview: Trip {
        if var trip = target {
            trip.insert(chosenDays, startingAt: startDay)
            return trip
        }
        guard keepsDays else {
            var trip = emptyTrip(dayCount: 0)
            trip.addToPlan(chosenStops)
            return trip
        }
        let chosen = chosenDays
        var trip = emptyTrip(dayCount: max(brief?.dayCount ?? 1, chosen.count))
        trip.insert(chosen, startingAt: 0)
        return trip
    }

    /// The saved trip's identifier.
    func save() async -> String? {
        if let target {
            let imported = chosenDays
            let start = startDay
            let saved = await TripLibrary.shared.update(target.id) { $0.insert(imported, startingAt: start) }
            return saved ? target.id : nil
        }
        let trip = preview
        return await TripLibrary.shared.create(trip) ? trip.id : nil
    }

    /// Keeps the ticked places for the trip without giving them a day.
    func saveToPlan() async -> String? {
        let stops = chosenStops
        if let target {
            let saved = await TripLibrary.shared.update(target.id) { $0.addToPlan(stops) }
            return saved ? target.id : nil
        }
        var trip = emptyTrip(dayCount: brief?.dayCount ?? 0)
        trip.addToPlan(stops)
        return await TripLibrary.shared.create(trip) ? trip.id : nil
    }

    func saveToSavedPlaces() async -> Bool {
        let stops = chosenStops
        return await TripLibrary.shared.updateSaved { _ = $0.add(stops) }
    }
}
