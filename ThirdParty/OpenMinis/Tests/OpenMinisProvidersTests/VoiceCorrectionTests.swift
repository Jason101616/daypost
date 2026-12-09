import XCTest
@testable import OpenMinisProviders

/// Upstream's voice correction, on Daypost's helper connections; no network.
@MainActor
final class VoiceCorrectionTests: XCTestCase {
    private let connection = OpenMinisConnection(api: .openAIChat, apiKey: "k", baseURL: "https://a.example.com", model: "helper")

    func testPromptCarriesUpstreamsRulesTheVocabularyAndTheConversation() {
        let messages = [
            AssistantMessage(role: .user, parts: [.text("Open the Kubernetes dashboard")]),
            AssistantMessage(role: .assistant, parts: [.text("Do you mean kubectl or the Lens app?")]),
        ]
        let request = AssistantVoiceCorrection.request(transcript: "use cube cuddle", locale: "en-US", messages: messages, vocabulary: ["kubectl", " ", "kubectl"])
        XCTAssertTrue(request.system.contains("You fix speech-recognition errors"))
        XCTAssertTrue(request.system.contains("cube cuddle"), "upstream's western failure modes")
        XCTAssertTrue(request.prompt.hasSuffix("原文：use cube cuddle"))
        XCTAssertEqual(request.prompt.components(separatedBy: "kubectl").count - 1 >= 1, true)
        XCTAssertEqual(request.maxTokens, 512)
        XCTAssertEqual(AssistantVoiceCorrection.candidates(vocabulary: ["kubectl", " ", "kubectl"], locale: "en").map(\.term), ["kubectl"])
    }

    func testChineseKeysArePinyin() {
        XCTAssertEqual(AssistantVoiceCorrection.candidates(vocabulary: ["张三"], locale: "zh-CN").first?.phoneticKey, "zhangsan")
    }

    func testJudge() {
        XCTAssertEqual(AssistantVoiceCorrection.judge(original: "去石塘吃饭", response: "“去食堂吃饭”").corrected, "去食堂吃饭")
        XCTAssertEqual(AssistantVoiceCorrection.judge(original: "去石塘吃饭", response: "去石塘吃饭").rejected, nil)
        XCTAssertFalse(AssistantVoiceCorrection.judge(original: "去石塘吃饭", response: "去石塘吃饭").changed)
        let rewrite = AssistantVoiceCorrection.judge(original: "open the file", response: "Please close every window now")
        XCTAssertEqual(rewrite.rejected, "diff_too_large")
        XCTAssertEqual(rewrite.corrected, "open the file")
        XCTAssertEqual(AssistantVoiceCorrection.judge(original: "hi", response: "  ").rejected, "empty_response")
    }

    func testCorrectAsksWithThinkingOffAndFallsBack() async {
        let client = ScriptedClient([[.textDelta("please run kubectl get pods in the staging cluster now")]])
        var thinking = connection
        thinking.thinkingLevel = "high"
        let result = await AssistantVoiceCorrection.correct("please run cube cuddle get pods in the staging cluster now", locale: "en", messages: [], vocabulary: ["kubectl"],
                                                            connections: [thinking], client: client)
        XCTAssertEqual(result.corrected, "please run kubectl get pods in the staging cluster now", result.rejected ?? "")
        XCTAssertFalse(result.summary.isEmpty)
        XCTAssertNil(client.connections.first?.thinkingLevel, "upstream corrects with thinking off")
        XCTAssertEqual(client.systems.count, 1)

        let none = await AssistantVoiceCorrection.correct("hello", locale: "en", messages: [], vocabulary: [], connections: [], client: client)
        XCTAssertEqual(none.rejected, "no_model")
        XCTAssertEqual(none.corrected, "hello")

        let failing = ScriptedClient([])
        failing.failFirst = URLError(.notConnectedToInternet)
        let failed = await AssistantVoiceCorrection.correct("hello there", locale: "en", messages: [], vocabulary: [], connections: [connection], client: failing)
        XCTAssertEqual(failed.corrected, "hello there")
        XCTAssertNotNil(failed.rejected)
    }
}
