// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/NativeOffloads/{NLP,Speak}Offload.m
//
// Upstream's `apple-nlp` (NaturalLanguage, on the device) and `apple-speak`
// (AVSpeechSynthesizer) as Assistant tools, with their subcommands and JSON
// field names. [Daypost] `analyze` runs language, sentiment and entities
// (upstream adds tokens and parts of speech); `embed` returns at most 50
// words.
import Foundation
import NaturalLanguage
#if canImport(AVFoundation)
import AVFoundation
#endif

// MARK: - NLP (apple-nlp)

public enum LanguageAnalysis {
    public static let tasks = ["language", "tokenize", "pos", "ner", "sentiment", "embed", "analyze"]

    /// Upstream's `sentiment_label`.
    static func label(_ score: Double) -> String { score < -0.1 ? "negative" : score > 0.1 ? "positive" : "neutral" }

    static func language(_ text: String) -> [String: Any] {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 5)
            .sorted { $0.value > $1.value }
            .map { ["language": $0.key.rawValue, "confidence": $0.value] as [String: Any] }
        let dominant = recognizer.dominantLanguage
        return ["dominant": ["language": dominant?.rawValue ?? "unknown",
                             "confidence": dominant.flatMap { recognizer.languageHypotheses(withMaximum: 5)[$0] } ?? 0],
                "hypotheses": hypotheses]
    }

    static func tokenize(_ text: String, unit: String) -> [String: Any] {
        let units: [String: NLTokenUnit] = ["word": .word, "sentence": .sentence, "paragraph": .paragraph]
        let tokenizer = NLTokenizer(unit: units[unit] ?? .word)
        tokenizer.string = text
        let tokens = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { String(text[$0]) }
        return ["unit": units[unit] == nil ? "word" : unit, "tokens": tokens, "token_count": tokens.count]
    }

    static func partsOfSpeech(_ text: String) -> [String: Any] {
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        var tags: [[String: Any]] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .lexicalClass,
                             options: [.omitWhitespace, .omitPunctuation]) { tag, range in
            tags.append(["token": String(text[range]), "tag": tag?.rawValue ?? "Other"])
            return true
        }
        return ["tokens": tags, "count": tags.count]
    }

    static func entities(_ text: String) -> [String: Any] {
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = text
        var found: [[String: Any]] = []
        tagger.enumerateTags(in: text.startIndex..<text.endIndex, unit: .word, scheme: .nameType,
                             options: [.omitWhitespace, .omitPunctuation, .joinNames]) { tag, range in
            guard let tag, [.personalName, .placeName, .organizationName].contains(tag) else { return true }
            let location = text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound.samePosition(in: text.utf16) ?? text.utf16.startIndex)
            found.append(["text": String(text[range]), "type": tag.rawValue,
                          "range": ["location": location, "length": text[range].utf16.count]])
            return true
        }
        return ["entities": found, "count": found.count]
    }

    static func sentiment(_ text: String, perSentence: Bool) -> [String: Any] {
        func score(_ string: String) -> Double {
            let tagger = NLTagger(tagSchemes: [.sentimentScore])
            tagger.string = string
            return Double(tagger.tag(at: string.startIndex, unit: .paragraph, scheme: .sentimentScore).0?.rawValue ?? "0") ?? 0
        }
        let overall = score(text)
        var data: [String: Any] = ["score": overall, "label": label(overall)]
        if perSentence {
            let tokenizer = NLTokenizer(unit: .sentence)
            tokenizer.string = text
            data["per_sentence"] = tokenizer.tokens(for: text.startIndex..<text.endIndex).map { range -> [String: Any] in
                let sentence = String(text[range])
                let value = score(sentence)
                return ["text": sentence, "score": value, "label": label(value)]
            }
        }
        return data
    }

    static func embed(_ text: String) -> [String: Any]? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let language = recognizer.dominantLanguage ?? .english
        guard let embedding = NLEmbedding.wordEmbedding(for: language) else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = text
        let words = tokenizer.tokens(for: text.startIndex..<text.endIndex).prefix(50).map { range -> [String: Any] in
            let word = String(text[range])
            return ["word": word, "vector": embedding.vector(for: word.lowercased()) ?? NSNull(), "dimension": embedding.dimension]
        }
        return ["words": words, "model": "NLEmbedding.word/\(language.rawValue)"]
    }
}

public enum LanguageTools {
    public static func all() -> [any AssistantTool] { [TextAnalyzeTool()] }
}

struct TextAnalyzeTool: AssistantTool {
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "text_analyze",
            description: "Analyse text on this device with Apple's NaturalLanguage: detect its language, split it into words, sentences or paragraphs, tag parts of speech, find names of people, places and organisations, score sentiment (-1 to 1), get word vectors, or all at once (analyze).",
            parameters: [
                AssistantParameter("task", .string, "What to do.", required: true, enumValues: LanguageAnalysis.tasks),
                AssistantParameter("text", .string, "The text.", required: true),
                AssistantParameter("unit", .string, "For tokenize. Default word.", enumValues: ["word", "sentence", "paragraph"]),
                AssistantParameter("per_sentence", .boolean, "For sentiment: score each sentence too."),
            ],
            scope: .language, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let text = arguments.string("text") else { return .failure("No input text.") }
        let data: [String: Any]
        switch arguments.string("task")?.lowercased() ?? "analyze" {
        case "language": data = LanguageAnalysis.language(text)
        case "tokenize": data = LanguageAnalysis.tokenize(text, unit: arguments.string("unit")?.lowercased() ?? "word")
        case "pos": data = LanguageAnalysis.partsOfSpeech(text)
        case "ner": data = LanguageAnalysis.entities(text)
        case "sentiment": data = LanguageAnalysis.sentiment(text, perSentence: arguments.bool("per_sentence") ?? false)
        case "embed":
            guard let embedded = LanguageAnalysis.embed(text) else { return .failure("No word embedding is available for this language.") }
            data = embedded
        case "analyze":
            data = ["language": LanguageAnalysis.language(text), "sentiment": LanguageAnalysis.sentiment(text, perSentence: false),
                    "entities": LanguageAnalysis.entities(text)["entities"] ?? [], "text_length": text.count]
        case let other:
            return .failure("Unknown task \"\(other)\".")
        }
        return AssistantToolOutput(DeviceJSON.encode(data))
    }
}

// MARK: - Speak (apple-speak)

public struct SpeechVoice: Sendable, Equatable {
    public var id: String
    public var name: String
    public var language: String
    public var quality: String
    public var gender: String
    public init(id: String, name: String, language: String, quality: String, gender: String) {
        self.id = id
        self.name = name
        self.language = language
        self.quality = quality
        self.gender = gender
    }
}

public protocol SpeechOutput: Sendable {
    /// Speaks to the end (or until stopped); false when it was cut short.
    func speak(_ text: String, language: String?, rate: Double?, pitch: Double?, volume: Double?) async -> Bool
    func stop() async
    func voices() -> [SpeechVoice]
}

public enum SpeakTools {
    public static func all(_ output: any SpeechOutput) -> [any AssistantTool] { [SpeakTool(output: output), SpeechVoicesTool(output: output)] }
}

struct SpeakTool: AssistantTool {
    let output: any SpeechOutput
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "speak",
            description: "Say text aloud on this iPhone with a system voice, or stop speaking.",
            parameters: [
                AssistantParameter("text", .string, "What to say. Leave out with stop."),
                AssistantParameter("stop", .boolean, "Stop speaking now."),
                AssistantParameter("voice", .string, "BCP 47 language, e.g. en-US, zh-CN. Default: the text's language."),
                AssistantParameter("rate", .string, "0.0–1.0, default 0.5."),
                AssistantParameter("pitch", .string, "0.5–2.0, default 1.0."),
                AssistantParameter("volume", .string, "0.0–1.0, default 1.0."),
            ],
            scope: .speech, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        if arguments.bool("stop") == true {
            await output.stop()
            return AssistantToolOutput(DeviceJSON.encode(["status": "stopped"]))
        }
        guard let text = arguments.string("text") else { return .failure("No text provided.") }
        let clamp = { (name: String, range: ClosedRange<Double>) in arguments.string(name).flatMap(Double.init).map { min(max($0, range.lowerBound), range.upperBound) } }
        let rate = clamp("rate", 0...1)
        let completed = await output.speak(String(text.prefix(4000)), language: arguments.string("voice"), rate: rate,
                                           pitch: clamp("pitch", 0.5...2), volume: clamp("volume", 0...1))
        return AssistantToolOutput(DeviceJSON.encode([
            "text": text.count > 100 ? String(text.prefix(100)) + "..." : text, "voice": arguments.string("voice") ?? "auto",
            "rate": rate ?? 0.5, "characters": text.count, "status": completed ? "completed" : "stopped",
        ]))
    }
}

struct SpeechVoicesTool: AssistantTool {
    let output: any SpeechOutput
    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "speech_voices",
            description: "The system voices the speak tool can use.",
            parameters: [
                AssistantParameter("language", .string, "Language prefix, e.g. \"en\"."),
                AssistantParameter("quality", .string, "Filter.", enumValues: ["default", "enhanced", "premium"]),
            ],
            scope: .speech, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let prefix = arguments.string("language")?.lowercased()
        let quality = arguments.string("quality")?.lowercased()
        let voices = output.voices().filter {
            (prefix == nil || $0.language.lowercased().hasPrefix(prefix!)) && (quality == nil || $0.quality == quality)
        }
        let rows = voices.map { ["id": $0.id, "name": $0.name, "language": $0.language, "quality": $0.quality, "gender": $0.gender] }
        return AssistantToolOutput(DeviceJSON.encode(["count": rows.count, "voices": rows]))
    }
}

#if canImport(AVFoundation)
/// AVSpeechSynthesizer, as upstream's SpeakOffload.
public final class SystemSpeech: NSObject, SpeechOutput, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var finish: CheckedContinuation<Bool, Never>?
    private let lock = NSLock()

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    public func speak(_ text: String, language: String?, rate: Double?, pitch: Double?, volume: Double?) async -> Bool {
        await stop()
        let utterance = AVSpeechUtterance(string: text)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let code = language ?? recognizer.dominantLanguage?.rawValue ?? "en-US"
        utterance.voice = AVSpeechSynthesisVoice(language: code)
        // Upstream maps --rate 0…1 onto AVSpeechUtterance's range.
        if let rate {
            utterance.rate = AVSpeechUtteranceMinimumSpeechRate + Float(rate) * (AVSpeechUtteranceMaximumSpeechRate - AVSpeechUtteranceMinimumSpeechRate)
        }
        if let pitch { utterance.pitchMultiplier = Float(pitch) }
        if let volume { utterance.volume = Float(volume) }
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
        return await withCheckedContinuation { continuation in
            lock.withLock { finish = continuation }
            synthesizer.speak(utterance)
        }
    }

    public func stop() async {
        synthesizer.stopSpeaking(at: .immediate)
        resume(false)
    }

    public func voices() -> [SpeechVoice] {
        AVSpeechSynthesisVoice.speechVoices().map { voice in
            let quality = switch voice.quality {
            case .enhanced: "enhanced"
            case .premium: "premium"
            default: "default"
            }
            let gender = switch voice.gender {
            case .male: "male"
            case .female: "female"
            default: "unspecified"
            }
            return SpeechVoice(id: voice.identifier, name: voice.name, language: voice.language, quality: quality, gender: gender)
        }
    }

    private func resume(_ completed: Bool) {
        let continuation = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
            defer { finish = nil }
            return finish
        }
        continuation?.resume(returning: completed)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
        resume(true)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) { resume(false) }
}
#endif
