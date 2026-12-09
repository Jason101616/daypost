// Written for Daypost: audio_transcribe's recognizer. Upstream transcribes
// attached audio in its Linux shell; Daypost uses the system recognizer,
// on this device only (a language without an on-device model fails rather
// than sending the audio to Apple's servers).
#if os(iOS)
import Foundation
import LocalJournalCore
import Speech

struct AssistantAudioTranscriber: AudioTranscriber {
    enum Failure: LocalizedError {
        case notAllowed, unavailable, noOnDeviceModel
        var errorDescription: String? {
            switch self {
            case .notAllowed: "Speech recognition isn't allowed. The user can turn it on for Daypost in Settings."
            case .unavailable: "Speech recognition isn't available for this language right now."
            case .noOnDeviceModel: "This device can't recognize this language offline, and audio is never sent off the device for it."
            }
        }
    }

    func transcribe(_ url: URL, language: String?) async throws -> String {
        guard await Self.authorize() else { throw Failure.notAllowed }
        let locale = language.map(Locale.init(identifier:)) ?? Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
            throw Failure.unavailable
        }
        guard recognizer.supportsOnDeviceRecognition else { throw Failure.noOnDeviceModel }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                var resumed = false
                box.task = recognizer.recognitionTask(with: request) { result, error in
                    guard !resumed else { return }
                    if let result, result.isFinal {
                        resumed = true
                        continuation.resume(returning: result.bestTranscription.formattedString)
                    } else if let error {
                        resumed = true
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.task?.cancel()
        }
    }

    private final class TaskBox: @unchecked Sendable { var task: SFSpeechRecognitionTask? }

    private static func authorize() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default: return false
        }
    }
}
#endif
