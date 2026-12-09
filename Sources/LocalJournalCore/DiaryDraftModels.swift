import Foundation

public enum DiaryAIProvider: String, CaseIterable, Identifiable, Sendable {
    case anthropic
    case openAI
    case gemini
    case openRouter
    case xAI
    case kimi
    /// Any other server that speaks the OpenAI API: DeepSeek, Moonshot, Ollama.
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Google Gemini"
        case .openRouter: "OpenRouter"
        case .xAI: "xAI"
        case .kimi: "Kimi (Moonshot)"
        case .custom: "Other (OpenAI-compatible)"
        }
    }

    /// The short name used inside sentences.
    public var shortName: String {
        switch self {
        case .anthropic: "Anthropic"
        case .openAI: "OpenAI"
        case .gemini: "Gemini"
        case .openRouter: "OpenRouter"
        case .xAI: "xAI"
        case .kimi: "Kimi"
        case .custom: "your server"
        }
    }

    public var pickerSubtitle: String {
        switch self {
        case .anthropic: "Claude Sonnet 5.5, Opus 5.5 and Haiku 5.5 with an API key"
        case .openAI: "GPT, and OpenAI-compatible vendors"
        case .gemini: "Gemini models from Google AI Studio"
        case .openRouter: "Claude, GPT, Gemini, Llama and more with one key"
        case .xAI: "Grok models"
        case .kimi: "Kimi models from the Moonshot platform"
        case .custom: "DeepSeek, Groq, Ollama and more"
        }
    }

    public var keyPlaceholder: String {
        switch self {
        case .anthropic: "sk-ant-..."
        case .openAI, .custom: "sk-..."
        case .gemini: "AIza..."
        case .openRouter: "sk-or-..."
        case .xAI: "xai-..."
        case .kimi: "sk-..."
        }
    }

    /// Where a person creates a key. Nil for a server of their own.
    public var keyPage: URL? {
        switch self {
        case .anthropic: URL(string: "https://console.anthropic.com/settings/keys")
        case .openAI: URL(string: "https://platform.openai.com/api-keys")
        case .gemini: URL(string: "https://aistudio.google.com/apikey")
        case .openRouter: URL(string: "https://openrouter.ai/settings/keys")
        case .xAI: URL(string: "https://console.x.ai")
        case .kimi: URL(string: "https://platform.kimi.ai/console/api-keys")
        case .custom: nil
        }
    }

    public var keyPageHost: String? { keyPage?.host() }

    /// The provider's own API. Nil for a server of the person's own.
    public var officialBaseURL: URL? {
        switch self {
        case .anthropic: URL(string: "https://api.anthropic.com/v1")
        case .openAI: URL(string: "https://api.openai.com/v1")
        case .gemini: URL(string: "https://generativelanguage.googleapis.com/v1beta")
        case .openRouter: URL(string: "https://openrouter.ai/api/v1")
        case .xAI: URL(string: "https://api.x.ai/v1")
        case .kimi: URL(string: "https://api.moonshot.ai/v1")
        case .custom: nil
        }
    }

    /// These protocols are also spoken by relays, so the address may be changed.
    public var acceptsCustomBase: Bool { self == .anthropic || self == .openAI }

    public var needsBaseURL: Bool { self == .custom }

    /// Where this provider is listed in the public models.dev catalog.
    var catalogKey: String? {
        switch self {
        case .anthropic: "anthropic"
        case .openAI: "openai"
        case .gemini: "google"
        case .openRouter: "openrouter"
        case .xAI: "xai"
        case .kimi: "moonshotai"
        case .custom: nil
        }
    }

    /// Recommended models, best first. Only those the key can see are offered.
    /// They are also the built-in list when no other list can be had.
    public var suggestedModels: [String] {
        switch self {
        case .anthropic: ["claude-sonnet-5-5", "claude-opus-5-5", "claude-haiku-5-5"]
        case .openAI: ["gpt-6.2-sol", "gpt-6.2-astra"]
        case .gemini: ["gemini-3.8-flash", "gemini-2.5-flash"]
        case .openRouter: ["anthropic/claude-sonnet-5.5", "openai/gpt-6.2-sol", "google/gemini-3.8-flash"]
        case .xAI: ["grok-4.7", "grok-4.6"]
        case .kimi: ["kimi-k3", "kimi-k2.7-code"]
        case .custom: []
        }
    }

    /// Empty for a server whose models are not known in advance.
    public var defaultModel: String { suggestedModels.first ?? "" }
}

/// Which OpenAI protocol a server speaks.
public enum DiaryAIAPIFormat: String, CaseIterable, Identifiable, Sendable {
    case chatCompletions
    case responses

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .chatCompletions: "Chat Completions"
        case .responses: "Responses"
        }
    }
}

public enum DiaryDraftTone: String, CaseIterable, Identifiable, Sendable {
    case plain
    case warm

    public var id: String { rawValue }
}

/// Everything about one logical day that may leave the device. There is no
/// field for a coordinate, a photo, a file name or an identifier, so none of
/// those can reach a prompt.
public struct DiaryDraftContext: Equatable, Sendable {
    public struct Stay: Equatable, Sendable {
        public var arrival: Date
        public var departure: Date
        public var place: String?
    }

    public struct Trip: Equatable, Sendable {
        public var start: Date
        public var end: Date
        /// Nil when the parser is not confident about it.
        public var mode: FootprintTransportMode?
        public var distance: Double
    }

    public struct Photo: Equatable, Sendable {
        public var time: Date
        public var place: String?
        public var isVideo: Bool

        public init(time: Date, place: String? = nil, isVideo: Bool = false) {
            self.time = time
            self.place = place
            self.isVideo = isVideo
        }
    }

    /// `yyyy-MM-dd`, midnight to midnight.
    public var date: String
    public var timeZone: TimeZone
    public var stays: [Stay]
    public var trips: [Trip]
    public var photos: [Photo]
    public var title: String
    public var existingText: String

    public init(
        date: String,
        timeZone: TimeZone,
        stays: [Stay] = [],
        trips: [Trip] = [],
        photos: [Photo] = [],
        title: String = "",
        existingText: String = ""
    ) {
        self.date = date
        self.timeZone = timeZone
        self.stays = stays
        self.trips = trips
        self.photos = photos
        self.title = title
        self.existingText = existingText
    }

    public var isEmpty: Bool {
        stays.isEmpty && trips.isEmpty && photos.isEmpty
            && title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && existingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Gathers a day from what the journal already knows.
    ///
    /// With `includeLocations` off (the user hid location surfaces) the
    /// footprint and every place name are left out; photo times remain.
    public static func make(
        date: String,
        timeZone: TimeZone,
        footprint: FootprintDay?,
        placeNames: [JournalLocationName],
        media: [MediaRef],
        title: String,
        existingText: String,
        includeLocations: Bool
    ) -> DiaryDraftContext {
        var context = DiaryDraftContext(
            date: date, timeZone: timeZone, title: title, existingText: existingText
        )
        if includeLocations, let footprint, footprint.deletedAt == nil {
            context.stays = footprint.stays.map { stay in
                Stay(
                    arrival: stay.arrival,
                    departure: stay.departure,
                    place: FootprintPlaceNames.title(for: stay, in: placeNames)
                )
            }
            // Apple Health routes are never sent to an AI provider.
            context.trips = footprint.trips.filter { $0.source != .workout }.map { trip in
                Trip(
                    start: trip.start,
                    end: trip.end,
                    mode: trip.confidence >= 0.5 && trip.mode != .unknown ? trip.mode : nil,
                    distance: trip.distance
                )
            }
        }
        guard let interval = FootprintCalendar.interval(ofDay: date, in: timeZone) else { return context }
        var seen: [MediaRef] = []
        for ref in media {
            guard let time = ref.creationDate, time >= interval.start, time < interval.end,
                  !seen.contains(where: { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) })
            else { continue }
            seen.append(ref)
            var place: String?
            if includeLocations, let latitude = ref.latitude, let longitude = ref.longitude {
                let coordinate = FootprintCoordinate(latitude: latitude, longitude: longitude)
                place = FootprintPlaceNames.match(coordinate, in: placeNames)?.name.name
                    ?? ref.locationClusterKey.flatMap { key in
                        placeNames.first { $0.clusterKey == key }?.name
                    }
            }
            context.photos.append(Photo(time: time, place: place, isVideo: ref.mediaType == .video))
        }
        context.photos.sort { $0.time < $1.time }
        return context
    }
}

extension FootprintPlaceNames {
    /// What the footprint screen calls a stay: a name the user typed, then
    /// the source's own, then a looked-up one.
    public static func title(for stay: FootprintStay, in names: [JournalLocationName]) -> String? {
        let match = match(stay.center, in: names)
        if let match, match.userNamed { return match.name.name }
        return stay.sourceName ?? match?.name.name
    }
}

public enum DiaryDraftError: Error, Equatable, Sendable {
    case noData
    case missingKey
    case invalidKey
    /// Spaces or characters a key cannot contain.
    case invalidKeyFormat
    case invalidAddress
    case modelUnavailable
    case rateLimited
    case quotaExhausted
    case providerUnavailable
    case network(String)
    case rejected(String)
    case refused
    case emptyResponse
}

/// What a person can do about a failure, so the UI offers a button instead
/// of a sentence that points somewhere else.
public enum DiaryDraftErrorAction: Equatable, Sendable {
    case setup
    case updateKey
    case chooseModel
    case openConsole
    case retry
    case none
}

extension DiaryDraftError {
    public var action: DiaryDraftErrorAction {
        switch self {
        case .missingKey: .setup
        case .invalidKey, .invalidKeyFormat, .invalidAddress: .updateKey
        case .modelUnavailable: .chooseModel
        case .quotaExhausted: .openConsole
        case .rateLimited, .providerUnavailable, .network, .rejected, .refused, .emptyResponse: .retry
        case .noData: .none
        }
    }

    /// Setup may go on after these: the key itself was not refused. An
    /// invalid key never qualifies.
    public var allowsContinueAnyway: Bool {
        switch self {
        case .quotaExhausted, .network: true
        default: false
        }
    }

    /// Plain copy that names the cause. `providerName` reads inside a
    /// sentence ("the provider" is fine).
    public func message(providerName name: String, model: String = "") -> String {
        let lead = name.prefix(1).uppercased() + name.dropFirst()
        switch self {
        case .noData: return "Nothing to draft from yet. Add a note or a photo first."
        case .missingKey: return "AI isn't set up yet."
        case .invalidKey: return "\(lead) didn't accept this key. Check it and try again."
        case .invalidKeyFormat: return "That doesn't look like a key. Remove extra spaces or characters."
        case .invalidAddress: return "That address doesn't look right. Use a full address such as https://api.example.com/v1."
        case .modelUnavailable:
            return model.isEmpty ? "This model isn't available for your key." : "\(model) isn't available for your key."
        case .rateLimited: return "\(lead) is busy. Try again in a minute."
        case .quotaExhausted: return "\(lead) says your account is out of credit."
        case .providerUnavailable: return "\(lead) is having trouble. Try again later."
        case .network: return "Couldn't reach \(name). Check your connection."
        case let .rejected(detail): return "\(lead) rejected the request. \(detail)"
        case .refused: return "The model declined to write this draft."
        case .emptyResponse: return "\(lead) returned no text. Try again."
        }
    }

    public func message(provider: DiaryAIProvider, model: String = "") -> String {
        message(providerName: provider.shortName, model: model)
    }
}

extension DiaryDraftError: LocalizedError {
    public var errorDescription: String? { message(providerName: "the provider") }
}
