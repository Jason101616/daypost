// Written for Daypost, after OpenMinis's VoiceCorrectionEngine
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): a dictated message is
// checked by the Assistant's helper model for misheard names and terms before
// it is sent. Upstream's prompt, budgets, response cleanup and checks,
// unchanged: the conversation's rare terms and recent turns plus the user's own
// vocabulary as evidence, thinking off, a 5 s limit, and an answer that changes
// more than half the text is thrown away. Anything that fails keeps the
// transcript as dictated. Upstream's learned-correction database and typing
// statistics are not ported; the vocabulary is the list the user keeps.
import Foundation

public enum AssistantVoiceCorrection {
    public struct Result: Equatable, Sendable {
        public let original: String
        public let corrected: String
        public var changed: Bool { corrected != original }
        /// Upstream's rejectedReason: why the transcript was kept.
        public let rejected: String?
        /// Upstream's diffSummary, "石塘→食堂，张山→张三".
        public let summary: String
    }

    /// Upstream's TypedVocabularySource candidates, from the user's list.
    static func candidates(vocabulary: [String], locale: String) -> [CorrectionCandidate] {
        let normalizer = PhoneticNormalizerRegistry.normalizer(for: locale)
        var seen = Set<String>()
        return vocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .prefix(VoiceCorrectionConfig.maxCandidates)
            .map { term in
                CorrectionCandidate(
                    phoneticKey: normalizer?.normalize(term) ?? term.lowercased(), term: term,
                    confidence: 1, sourceIdentifier: "typed_vocabulary", evidence: term
                )
            }
    }

    /// Upstream's CorrectionContextBuilder over the chat's turns.
    static func context(_ messages: [AssistantMessage]) -> ConversationContext {
        let sources = messages.compactMap { message -> CorrectionSourceMessage? in
            guard message.role != .tool, !message.text.isEmpty, !AgentCallback.isCallbackText(message.text) else { return nil }
            return CorrectionSourceMessage(role: message.role == .user ? .user : .assistant, text: message.text)
        }
        return CorrectionContextBuilder.build(messages: sources)
    }

    /// The request upstream sends.
    static func request(transcript: String, locale: String, messages: [AssistantMessage], vocabulary: [String])
        -> (system: String, prompt: String, maxTokens: Int) {
        let profile = CorrectionLanguageProfile.resolve(locale: locale, transcript: transcript)
        let prompt = LLMCorrectionStrategy.buildPrompt(
            transcript: transcript, candidates: candidates(vocabulary: vocabulary, locale: locale),
            context: context(messages), profile: profile
        )
        return (LLMCorrectionStrategy.systemPrompt(for: profile), prompt,
                LLMCorrectionStrategy.correctionMaxTokens(transcriptChars: transcript.count, modelCap: nil))
    }

    /// Upstream's checks on the model's answer.
    static func judge(original: String, response: String) -> Result {
        let corrected = LLMCorrectionStrategy.cleanResponse(response)
        guard !corrected.isEmpty else { return Result(original: original, corrected: original, rejected: "empty_response", summary: "") }
        guard corrected != original else { return Result(original: original, corrected: original, rejected: nil, summary: "") }
        if VoiceCorrectionDiff.charChangeRatio(from: original, to: corrected) > VoiceCorrectionConfig.maxCharChangeRatio {
            return Result(original: original, corrected: original, rejected: "diff_too_large", summary: "")
        }
        let pairs = VoiceCorrectionDiff.tokenPairs(from: original, to: corrected)
        return Result(original: original, corrected: corrected, rejected: nil,
                      summary: pairs.map { "\($0.from)→\($0.to)" }.joined(separator: "，"))
    }

    /// Corrects `transcript`; always returns, keeping it when anything fails.
    public static func correct(
        _ transcript: String, locale: String, messages: [AssistantMessage], vocabulary: [String],
        connections: [OpenMinisConnection]
    ) async -> Result {
        await correct(transcript, locale: locale, messages: messages, vocabulary: vocabulary,
                      connections: connections, client: LiveAssistantModelClient())
    }

    static func correct(
        _ transcript: String, locale: String, messages: [AssistantMessage], vocabulary: [String],
        connections: [OpenMinisConnection], client: any AssistantModelClient,
        budget: TimeInterval = TimeInterval(VoiceCorrectionConfig.correctionBudgetMs) / 1000
    ) async -> Result {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return Result(original: transcript, corrected: transcript, rejected: "empty_input", summary: "") }
        guard !connections.isEmpty else { return Result(original: text, corrected: text, rejected: "no_model", summary: "") }
        let request = request(transcript: text, locale: locale, messages: messages, vocabulary: vocabulary)
        let answer: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                for connection in connections {
                    guard !Task.isCancelled else { return nil }
                    var thinkingOff = connection
                    thinkingOff.thinkingLevel = nil
                    do {
                        let stream = try await client.stream(
                            connection: thinkingOff, seesImages: false,
                            messages: [AgentMessage(role: .user, parts: [.text(request.prompt)])],
                            system: request.system, tools: [], maxTokens: request.maxTokens
                        )
                        var text = ""
                        for try await event in stream { if case .textDelta(let delta) = event { text += delta } }
                        return text
                    } catch {
                        continue
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(budget * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let answer else { return Result(original: text, corrected: text, rejected: "llm_timeout_or_error", summary: "") }
        return judge(original: text, response: answer)
    }
}
