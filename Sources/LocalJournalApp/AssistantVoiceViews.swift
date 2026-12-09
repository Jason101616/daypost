// Written for Daypost, after OpenMinis's voice input and read-aloud
// (SpeechRecognitionManager, AIChatViewModel+Speech, SpeechPlayerControl,
// VoiceOutputPreferences; https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// dictation into the Assistant's composer and its replies read aloud with the
// system voice. Dictation runs only on this device, so audio never leaves it.
// iPhone and iPad.
#if os(iOS)
import AVFoundation
import Speech
import SwiftUI
import LocalJournalCore

@MainActor
@Observable
final class AssistantSpeaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = AssistantSpeaker()

    /// The message read now, or nil.
    private(set) var speakingMessage: UUID?
    private(set) var isPaused = false
    /// Why the chosen voice service isn't reading (it falls back to the system voice).
    private(set) var serviceProblem: String?

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var stream = AssistantSpeechStream()
    @ObservationIgnored let keys = AssistantVoiceKeys()
    /// Upstream's cloud read-aloud: pieces turned into audio one at a time.
    @ObservationIgnored private var cloudQueue: [String] = []
    @ObservationIgnored private var cloudTask: Task<Void, Never>?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var playing: CheckedContinuation<Void, Never>?
    /// Utterances handed to the synthesizer and not finished yet.
    @ObservationIgnored private var pending: Set<ObjectIdentifier> = []

    private enum Keys {
        static let readReplies = "assistant.readReplies"
        static let speed = "assistant.speechSpeed"
        static let voice = "assistant.speechVoice"
        static let service = "assistant.voiceOutput"
    }

    /// The voice service; the system voice unless a vendor was chosen.
    var service: AssistantVoiceOutputConfig {
        get {
            access(keyPath: \.service)
            return defaults.data(forKey: Keys.service).flatMap { try? JSONDecoder().decode(AssistantVoiceOutputConfig.self, from: $0) }
                ?? AssistantVoiceOutputConfig()
        }
        set {
            withMutation(keyPath: \.service) { defaults.set(try? JSONEncoder().encode(newValue), forKey: Keys.service) }
            serviceProblem = nil
        }
    }

    /// The vendor's key is on this device (iCloud Keychain brings it from others).
    func hasKey(_ vendor: String) -> Bool { !(keys.key(vendor) ?? "").isEmpty }

    func setKey(_ key: String, _ vendor: String) {
        keys.setKey(key, vendor)
        withMutation(keyPath: \.service) {}
        serviceProblem = nil
    }

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Upstream's Read Replies Aloud (off by default).
    var readsReplies: Bool {
        get { access(keyPath: \.readsReplies); return defaults.bool(forKey: Keys.readReplies) }
        set {
            withMutation(keyPath: \.readsReplies) { defaults.set(newValue, forKey: Keys.readReplies) }
            if !newValue { stop() }
        }
    }

    var speed: Float {
        get { access(keyPath: \.speed); return defaults.object(forKey: Keys.speed) as? Float ?? 1 }
        set {
            withMutation(keyPath: \.speed) { defaults.set(newValue, forKey: Keys.speed) }
            // Upstream re-rates the playing cloud audio at once.
            player?.rate = newValue
        }
    }

    /// A system voice's identifier; empty picks one by the text's language.
    var voiceID: String {
        get { access(keyPath: \.voiceID); return defaults.string(forKey: Keys.voice) ?? "" }
        set { withMutation(keyPath: \.voiceID) { defaults.set(newValue, forKey: Keys.voice) } }
    }

    var isSpeaking: Bool { speakingMessage != nil }

    private var isPlayingCloud: Bool { cloudTask != nil }

    /// The voices worth offering: the user's languages, English and Chinese.
    static var voices: [AVSpeechSynthesisVoice] {
        let languages = Set((Locale.preferredLanguages + ["en", "zh"]).map { String($0.prefix(2)) })
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { languages.contains(String($0.language.prefix(2))) }
            .sorted { a, b in
                if a.language != b.language { return a.language < b.language }
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                return a.name < b.name
            }
    }

    // MARK: Reading

    /// Upstream's readReplyFromStart.
    func read(_ message: AssistantMessage) {
        stop()
        stream.skip(messageID: message.id, text: message.text)
        speak(message.text, for: message.id)
    }

    /// Follows the chat on screen: reads each new sentence of its replies when
    /// Read Replies Aloud is on.
    func follow(_ chat: AssistantChat) {
        guard let last = chat.conversation.messages.last, last.role == .assistant else { return }
        guard readsReplies, !AssistantDictation.shared.isRecording else {
            stream.skip(messageID: last.id, text: last.text)
            return
        }
        if let piece = stream.feed(messageID: last.id, text: last.text, finished: !chat.isRunning) {
            speak(piece, for: last.id)
        }
    }

    /// The chat was opened: what is there already is not read.
    func started(_ chat: AssistantChat) {
        let last = chat.conversation.messages.last
        stream.skip(messageID: last?.id, text: last?.text ?? "")
    }

    func togglePause() {
        if isPaused {
            synthesizer.continueSpeaking()
            player?.play()
            isPaused = false
        } else if synthesizer.isSpeaking || isPlayingCloud {
            synthesizer.pauseSpeaking(at: .word)
            player?.pause()
            isPaused = true
        }
    }

    /// Upstream's speed chip: the next step, from the next sentence.
    func nextSpeed() {
        speed = AssistantSpeech.nextSpeed(after: speed)
    }

    func stop() {
        if synthesizer.isSpeaking || synthesizer.isPaused { synthesizer.stopSpeaking(at: .immediate) }
        pending = []
        cloudQueue = []
        cloudTask?.cancel()
        cloudTask = nil
        player?.stop()
        player = nil
        playing?.resume()
        playing = nil
        speakingMessage = nil
        isPaused = false
        deactivate()
    }

    private func speak(_ raw: String, for message: UUID) {
        let chinese = AssistantSpeech.language(for: raw) == "zh-CN"
        let text = VoiceTextSanitizer.sanitize(raw) { host in
            chinese ? VoiceTextSanitizer.chineseLink(host) : VoiceTextSanitizer.englishLink(host)
        }
        guard !text.isEmpty else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        speakingMessage = message
        if !service.usesSystemVoice {
            cloudQueue.append(text)
            runCloud()
            return
        }
        speakWithSystem(text)
    }

    private func speakWithSystem(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        let language = AssistantSpeech.language(for: text)
        if !voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: voiceID) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: language)
        }
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                             max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * speed))
        pending.insert(ObjectIdentifier(utterance))
        synthesizer.speak(utterance)
    }

    // MARK: Voice service

    private func runCloud() {
        guard cloudTask == nil else { return }
        let voiceService = AssistantVoiceService(config: service, keys: keys)
        cloudTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, !self.cloudQueue.isEmpty {
                let text = self.cloudQueue.removeFirst()
                do {
                    let audio = try await voiceService.synthesize(text, speed: 1)
                    guard !Task.isCancelled else { return }
                    await self.play(audio)
                } catch {
                    guard !Task.isCancelled else { return }
                    // Upstream falls back to the system voice; the rest of
                    // this reading goes there too.
                    self.serviceProblem = Self.describe(error, vendor: voiceService.config.vendor ?? "")
                    for piece in [text] + self.cloudQueue { self.speakWithSystem(piece) }
                    self.cloudQueue = []
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.cloudTask = nil
            self.finishedIfIdle()
        }
    }

    private func play(_ audio: Data) async {
        guard let player = try? AVAudioPlayer(data: audio) else { return }
        player.delegate = self
        player.enableRate = true
        player.rate = speed
        self.player = player
        await withCheckedContinuation { continuation in
            playing = continuation
            if !player.play() { playing = nil; continuation.resume() }
        }
        self.player = nil
    }

    private func audioFinished() {
        playing?.resume()
        playing = nil
    }

    static func describe(_ error: Error, vendor: String) -> String {
        let name = AssistantVoiceVendors.vendor(vendor)?.name ?? vendor
        switch error as? AssistantVoiceService.Failure {
        case .needsKey: return String(localized: "\(name) needs sign-in: add its API key in Me › Assistant › Voice. Reading with the system voice.")
        case .unsupported: return String(localized: "\(name) can't read with this key. Reading with the system voice.")
        case .systemVoice, nil: return String(localized: "\(name) didn't answer: \(error.localizedDescription) Reading with the system voice.")
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.audioFinished() }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.audioFinished() }
    }

    /// A late cancel from an earlier stop() is not in `pending` any more.
    private func finished(_ utterance: ObjectIdentifier) {
        guard pending.remove(utterance) != nil else { return }
        finishedIfIdle()
    }

    private func finishedIfIdle() {
        guard pending.isEmpty, cloudTask == nil else { return }
        speakingMessage = nil
        isPaused = false
        deactivate()
    }

    private func deactivate() {
        guard !AssistantDictation.shared.isRecording else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.finished(id) }
    }
}

/// Upstream's SpeechRecognitionManager, on-device only.
@MainActor
@Observable
final class AssistantDictation {
    static let shared = AssistantDictation()
    /// Upstream's Chat with Voice: the next composer to appear starts listening.
    var startsOnOpen = false

    private(set) var isRecording = false
    /// 0…1, for the button's level ring.
    private(set) var level: Float = 0
    private(set) var problem: String?

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private let engine = AVAudioEngine()
    @ObservationIgnored private var request: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored private var task: SFSpeechRecognitionTask?
    @ObservationIgnored private var onText: ((String) -> Void)?

    private static let localeKey = "assistant.dictationLocale"
    private static let correctionKey = "assistant.voiceCorrection"
    private static let vocabularyKey = "assistant.voiceVocabulary"

    /// Upstream's voice correction: the helper model fixes misheard names and
    /// terms. Upstream runs it from a button; Daypost runs it when dictation
    /// stops, so it is off until the user turns it on.
    var correctsDictation: Bool {
        get { access(keyPath: \.correctsDictation); return defaults.bool(forKey: Self.correctionKey) }
        set { withMutation(keyPath: \.correctsDictation) { defaults.set(newValue, forKey: Self.correctionKey) } }
    }

    /// The user's names and terms, one per line.
    var vocabulary: String {
        get { access(keyPath: \.vocabulary); return defaults.string(forKey: Self.vocabularyKey) ?? "" }
        set { withMutation(keyPath: \.vocabulary) { defaults.set(newValue, forKey: Self.vocabularyKey) } }
    }

    private(set) var isCorrecting = false
    /// The last fix applied to the draft, until it is sent or undone.
    var lastFix: AssistantVoiceCorrection.Result?

    /// Checks the transcript; returns the text to put in the draft.
    func correct(_ transcript: String, messages: [AssistantMessage]) async -> String {
        lastFix = nil
        let connections = AssistantHub.shared.helperConnections()
        guard correctsDictation, !connections.isEmpty, !transcript.trimmingCharacters(in: .whitespaces).isEmpty else { return transcript }
        isCorrecting = true
        defer { isCorrecting = false }
        let result = await AssistantVoiceCorrection.correct(
            transcript, locale: locale.identifier, messages: messages,
            vocabulary: vocabulary.split(whereSeparator: \.isNewline).map(String.init), connections: connections
        )
        if result.changed { lastFix = result }
        return result.corrected
    }

    /// Empty follows the device's language.
    var localeID: String {
        get { access(keyPath: \.localeID); return defaults.string(forKey: Self.localeKey) ?? "" }
        set { withMutation(keyPath: \.localeID) { defaults.set(newValue, forKey: Self.localeKey) } }
    }

    var locale: Locale { localeID.isEmpty ? Locale.current : Locale(identifier: localeID) }

    static var locales: [Locale] {
        SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
    }

    static func name(_ locale: Locale) -> String {
        Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier
    }

    /// Starts listening; `onText` gets the whole transcript so far.
    func start(onText: @escaping (String) -> Void) async {
        guard !isRecording else { return }
        problem = nil
        guard await Self.permitted() else {
            problem = String(localized: "Allow the microphone and speech recognition for Daypost in Settings.")
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            problem = String(localized: "On-device dictation isn't available for \(Self.name(locale)). Pick another language in Me › Assistant › Voice.")
            return
        }
        AssistantSpeaker.shared.stop()
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(request) { [weak self] level in
                Task { @MainActor in self?.level = level }
            })
            engine.prepare()
            try engine.start()
        } catch {
            problem = String(localized: "The microphone couldn't start.")
            tearDown()
            return
        }
        self.request = request
        self.onText = onText
        isRecording = true
        task = recognizer.recognitionTask(with: request, resultHandler: Self.results { [weak self] text, done in
            Task { @MainActor in
                guard let self else { return }
                if let text { self.onText?(text) }
                if done { self.tearDown() }
            }
        })
    }

    func stop() {
        guard isRecording else { return }
        request?.endAudio()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        isRecording = false
        level = 0
    }

    private func tearDown() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request = nil
        task = nil
        onText = nil
        isRecording = false
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated private static func permitted() async -> Bool {
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard speech else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    // Made outside the main actor: the audio and recognition callbacks run on
    // their own threads, and a main-actor closure there stops the app.
    nonisolated private static func tap(
        _ request: SFSpeechAudioBufferRecognitionRequest, level report: @escaping @Sendable (Float) -> Void
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            request.append(buffer)
            report(level(buffer))
        }
    }

    nonisolated private static func results(
        _ deliver: @escaping @Sendable (String?, Bool) -> Void
    ) -> (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            deliver(result?.bestTranscription.formattedString, error != nil || (result?.isFinal ?? false))
        }
    }

    /// Upstream's computeRMS, scaled to 0…1.
    nonisolated private static func level(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += data[index] * data[index] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        return min(1, rms * 20)
    }
}

/// The composer's microphone: tap to dictate, tap again to stop.
struct AssistantDictationButton: View {
    @Binding var draft: String
    /// The chat so far, the evidence for correcting what was heard.
    var messages: [AssistantMessage] = []
    private var dictation: AssistantDictation { .shared }
    @State private var base = ""
    @State private var heard = ""

    private func toggle() {
        if dictation.isRecording {
            dictation.stop()
        } else {
            base = draft.isEmpty || draft.hasSuffix(" ") || draft.hasSuffix("\n") ? draft : draft + " "
            heard = ""
            Task {
                await dictation.start { text in
                    heard = text
                    draft = base + text
                }
            }
        }
    }

    var body: some View {
        Button {
            toggle()
        } label: {
            Image(systemName: dictation.isRecording ? "stop.circle.fill" : "mic")
                .font(.title3)
                .foregroundStyle(dictation.isRecording ? .red : .accentColor)
                .padding(4)
                .background {
                    if dictation.isRecording {
                        Circle().fill(.red.opacity(0.15)).scaleEffect(1 + CGFloat(dictation.level))
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(dictation.isCorrecting)
        .onAppear {
            guard dictation.startsOnOpen else { return }
            dictation.startsOnOpen = false
            if !dictation.isRecording { toggle() }
        }
        .onChange(of: dictation.isRecording) { _, recording in
            guard !recording, !heard.isEmpty else { return }
            let transcript = heard
            heard = ""
            Task {
                let fixed = await dictation.correct(transcript, messages: messages)
                // Only if the draft is still what was dictated.
                if fixed != transcript, draft == base + transcript { draft = base + fixed }
                else if fixed != transcript { dictation.lastFix = nil }
            }
        }
        .accessibilityLabel(dictation.isRecording ? "Stop dictation" : "Dictate")
        .accessibilityIdentifier("assistant-dictate")
    }
}

/// Upstream's correction summary line: what was fixed, and Undo.
struct AssistantDictationFixBar: View {
    @Binding var draft: String
    private var dictation: AssistantDictation { .shared }

    var body: some View {
        if dictation.isCorrecting {
            Label("Checking what was heard…", systemImage: "waveform.badge.magnifyingglass")
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityIdentifier("assistant-dictation-checking")
        } else if let fix = dictation.lastFix {
            HStack {
                Label(fix.summary.isEmpty ? String(localized: "Fixed what was heard") : fix.summary, systemImage: "wand.and.stars")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button("Undo") {
                    if let range = draft.range(of: fix.corrected, options: .backwards) {
                        draft.replaceSubrange(range, with: fix.original)
                    }
                    dictation.lastFix = nil
                }
                .font(.caption)
                .accessibilityIdentifier("assistant-dictation-undo")
            }
            .accessibilityIdentifier("assistant-dictation-fix")
        }
    }
}

/// Upstream's SpeechPlayerControl, compact: pause, speed, stop.
struct AssistantSpeechBar: View {
    private var speaker: AssistantSpeaker { .shared }

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "speaker.wave.2.fill").foregroundStyle(.secondary)
            Text(speaker.isPaused ? "Paused" : "Reading aloud").font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Button(AssistantSpeech.speedLabel(speaker.speed)) { speaker.nextSpeed() }
                .font(.footnote.monospacedDigit())
                .accessibilityLabel("Speed \(AssistantSpeech.speedLabel(speaker.speed))")
            Button { speaker.togglePause() } label: {
                Image(systemName: speaker.isPaused ? "play.fill" : "pause.fill")
            }
            .accessibilityLabel(speaker.isPaused ? "Resume" : "Pause")
            Button { speaker.stop() } label: { Image(systemName: "stop.fill") }
                .accessibilityLabel("Stop reading")
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(.thinMaterial)
        .accessibilityIdentifier("assistant-speech-bar")
    }
}

/// Me › Assistant › Voice.
struct AssistantVoiceSettingsView: View {
    private var speaker: AssistantSpeaker { .shared }
    private var dictation: AssistantDictation { .shared }

    var body: some View {
        Form {
            Section {
                Toggle("Read Replies Aloud", isOn: Binding(get: { speaker.readsReplies }, set: { speaker.readsReplies = $0 }))
                    .accessibilityIdentifier("assistant-read-replies")
                Picker("Speed", selection: Binding(get: { speaker.speed }, set: { speaker.speed = $0 })) {
                    ForEach(AssistantSpeech.speedSteps, id: \.self) { Text(AssistantSpeech.speedLabel($0)).tag($0) }
                }
                Picker("Voice", selection: Binding(get: { speaker.voiceID }, set: { speaker.voiceID = $0 })) {
                    Text("Automatic").tag("")
                    ForEach(AssistantSpeaker.voices, id: \.identifier) { voice in
                        Text("\(voice.name) · \(AssistantDictation.name(Locale(identifier: voice.language)))").tag(voice.identifier)
                    }
                }
                .accessibilityIdentifier("assistant-voice-picker")
                Button("Play a Sample") {
                    speaker.read(AssistantMessage(role: .assistant, parts: [.text(String(localized: "This is how the Assistant's replies sound."))]))
                }
            } header: {
                Text("Read Aloud")
            } footer: {
                Text("Replies are read with the voices on this device. Automatic reads Chinese with a Chinese voice and everything else with an English one.")
            }
            serviceSection
            Section {
                Picker("Language", selection: Binding(get: { dictation.localeID }, set: { dictation.localeID = $0 })) {
                    Text("Device Language").tag("")
                    ForEach(AssistantDictation.locales, id: \.identifier) { locale in
                        Text(AssistantDictation.name(locale)).tag(locale.identifier)
                    }
                }
                .accessibilityIdentifier("assistant-dictation-language")
                Toggle("Correct What Was Heard", isOn: Binding(get: { dictation.correctsDictation }, set: { dictation.correctsDictation = $0 }))
                    .accessibilityIdentifier("assistant-voice-correction")
                if dictation.correctsDictation {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your Names and Terms").font(.subheadline)
                        TextEditor(text: Binding(get: { dictation.vocabulary }, set: { dictation.vocabulary = $0 }))
                            .frame(minHeight: 80)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("assistant-voice-vocabulary")
                    }
                }
            } header: {
                Text("Dictation")
            } footer: {
                Text("Tap the microphone in a chat to dictate. Speech is recognized on this iPhone; the audio never leaves it. With correction on, the text (not the audio) goes to your AI provider with the recent chat and your names and terms, one per line, to fix misheard words before you send it.")
            }
        }
        .navigationTitle("Voice")
    }

    @State private var keyDraft = ""

    private var vendor: AssistantVoiceVendor? { speaker.service.vendor.flatMap(AssistantVoiceVendors.vendor) }

    private func update(_ change: (inout AssistantVoiceOutputConfig) -> Void) {
        var config = speaker.service
        change(&config)
        speaker.service = config
    }

    /// Upstream's Voice Services, API-key vendors only.
    @ViewBuilder
    private var serviceSection: some View {
        Section {
            Picker("Voice Service", selection: Binding(
                get: { speaker.service.vendor ?? "" },
                set: { id in speaker.service = AssistantVoiceOutputConfig(vendor: id.isEmpty ? nil : id) }
            )) {
                Text("System Voice").tag("")
                ForEach(AssistantVoiceVendors.all) { Text($0.name).tag($0.id) }
            }
            .accessibilityIdentifier("assistant-voice-service")
            if let vendor {
                let defaults = AssistantVoiceVendors.defaults(vendor.id)
                LabeledContent("API Key") {
                    if speaker.hasKey(vendor.id) {
                        Text("Saved").foregroundStyle(.secondary)
                    } else {
                        Text("Needs sign-in").foregroundStyle(.orange)
                    }
                }
                .accessibilityIdentifier("assistant-voice-key-status")
                SecureField(speaker.hasKey(vendor.id) ? "Replace key" : "Paste API key", text: $keyDraft)
                    .textContentType(.password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit {
                        speaker.setKey(keyDraft, vendor.id)
                        keyDraft = ""
                    }
                    .accessibilityIdentifier("assistant-voice-key")
                if speaker.hasKey(vendor.id) {
                    Button("Remove Key", role: .destructive) { speaker.setKey("", vendor.id) }
                }
                TextField("Base URL (\(vendor.baseURL))", text: Binding(
                    get: { speaker.service.baseURL ?? "" }, set: { value in update { $0.baseURL = value.isEmpty ? nil : value } }
                ))
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                TextField("Model (\(defaults?.model ?? ""))", text: Binding(
                    get: { speaker.service.model ?? "" }, set: { value in update { $0.model = value.isEmpty ? nil : value } }
                ))
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                if vendor.voices.isEmpty {
                    TextField("Voice (\(defaults?.voice ?? ""))", text: Binding(
                        get: { speaker.service.voice ?? "" }, set: { value in update { $0.voice = value.isEmpty ? nil : value } }
                    ))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                } else {
                    Picker("Voice", selection: Binding(
                        get: { speaker.service.voice ?? "" }, set: { value in update { $0.voice = value.isEmpty ? nil : value } }
                    )) {
                        Text("Default").tag("")
                        ForEach(vendor.voices) { Text($0.name).tag($0.id) }
                    }
                }
                if let problem = speaker.serviceProblem {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Voice Service")
        } footer: {
            if let vendor {
                Text("Text read aloud is sent to \(vendor.name) with your key to make the audio. The key is kept in your iCloud Keychain. \(vendor.note ?? "")")
            } else {
                Text("The system voice reads on this iPhone. A voice service sends the text it reads to that company.")
            }
        }
    }
}
#endif
