// Written for Daypost. Upstream reads attached PDFs and audio with tools in
// its Linux shell (pdftotext, ffmpeg + a speech model); Daypost has no shell,
// so file_read takes a PDF's text with PDFKit and audio_transcribe uses the
// system's on-device speech recognition.
import Foundation
#if canImport(PDFKit)
import PDFKit
#endif

public enum AssistantDocumentText {
    public static let audioExtensions: Set<String> = ["m4a", "mp3", "wav", "aac", "caf", "aif", "aiff", "flac", "mp4", "mov", "m4v"]

    /// A PDF's text, each page under a "--- Page N ---" line; nil when it has none.
    public static func pdf(_ data: Data) -> String? {
        #if canImport(PDFKit)
        guard let document = PDFDocument(data: data) else { return nil }
        var pages: [String] = []
        for index in 0..<document.pageCount {
            let text = document.page(at: index)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            pages.append("--- Page \(index + 1) ---\n\(text)")
        }
        let joined = pages.joined(separator: "\n\n")
        let hasText = pages.contains { !$0.split(separator: "\n", maxSplits: 1).dropFirst().joined().isEmpty }
        return hasText ? joined : nil
        #else
        return nil
        #endif
    }
}

/// Turns an audio file into text on this device.
public protocol AudioTranscriber: Sendable {
    func transcribe(_ url: URL, language: String?) async throws -> String
}

/// audio_transcribe: an attached or saved recording, as text.
public struct AudioTranscribeTool: AssistantTool {
    let workspace: AssistantWorkspace
    let transcriber: any AudioTranscriber
    public init(workspace: AssistantWorkspace, transcriber: any AudioTranscriber) {
        self.workspace = workspace
        self.transcriber = transcriber
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "audio_transcribe",
            description: "Transcribe an audio or video file in your workspace (e.g. one the user attached, under /attachments/uploads) into text. Recognition runs on this device; nothing is uploaded for it. Supports m4a, mp3, wav, aac, caf, aiff, flac, mp4 and mov.",
            parameters: [
                .init("path", .string, "Path of the audio file", required: true),
                .init("language", .string, "Spoken language as a locale code, e.g. en-US or zh-CN (default: the device's language)"),
            ],
            scope: .none, effect: .read
        )
    }

    /// Transcribing a file in a folder the user added is asked once per conversation.
    public func readScope(_ arguments: AssistantArguments) -> AssistantScope {
        workspace.isInMount(arguments.string("path") ?? "") ? .folders : .none
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let path = arguments.string("path") else { return .failure("Error: Missing required 'path' parameter") }
        guard let url = workspace.resolve(path), FileManager.default.fileExists(atPath: url.path) else {
            return .failure("Error: No such file: \(path)")
        }
        guard AssistantDocumentText.audioExtensions.contains(url.pathExtension.lowercased()) else {
            return .failure("Error: \(path) is not an audio file this tool reads.")
        }
        do {
            let text = try await transcriber.transcribe(url, language: arguments.string("language"))
            guard !text.isEmpty else { return AssistantToolOutput("[\(path) | no speech recognized]") }
            return AssistantToolOutput("[\(path) | transcript]\n" + text)
        } catch {
            return .failure("Error transcribing \(path): \(error.localizedDescription)")
        }
    }
}
