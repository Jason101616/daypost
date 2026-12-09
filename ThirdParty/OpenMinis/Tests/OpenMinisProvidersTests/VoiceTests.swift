import XCTest
@testable import OpenMinisProviders

/// Upstream's read-aloud rules and text sanitizer.
final class VoiceTests: XCTestCase {
    func testSanitizerStripsMarkdownEmojiAndURLs() {
        XCTAssertEqual(VoiceTextSanitizer.sanitize("**Done** ✅ see [the docs](https://www.apple.com/x)"), "Done see the docs")
        XCTAssertEqual(VoiceTextSanitizer.sanitize("Go to https://www.example.com/a?b=1 now"), "Go to a link to example.com now")
        XCTAssertEqual(VoiceTextSanitizer.sanitize("打开 https://example.com", link: VoiceTextSanitizer.chineseLink), "打开 example.com 的链接")
        XCTAssertEqual(VoiceTextSanitizer.sanitize("Code:\n```swift\nlet a = 1\n```\n# Title\n- item"), "Code:\nTitle\nitem")
        XCTAssertEqual(VoiceTextSanitizer.sanitize("🔥🔥"), "")
    }

    func testSpeedSteps() {
        XCTAssertEqual(AssistantSpeech.nextSpeed(after: 1.0), 1.25)
        XCTAssertEqual(AssistantSpeech.nextSpeed(after: 2.0), 1.0)
        XCTAssertEqual(AssistantSpeech.nextSpeed(after: 3.0), 1.25, "unknown starts over")
        XCTAssertEqual(AssistantSpeech.speedSteps.map(AssistantSpeech.speedLabel), ["1×", "1.25×", "1.5×", "2×"])
    }

    func testLanguage() {
        XCTAssertEqual(AssistantSpeech.language(for: "Hello"), "en-US")
        XCTAssertEqual(AssistantSpeech.language(for: "今天 was good"), "zh-CN")
    }

    func testTakeCutsAtTheLastSentenceEnd() {
        XCTAssertEqual(AssistantSpeech.take("One. Two! Thr", force: false).speak, "One. Two!")
        XCTAssertEqual(AssistantSpeech.take("One. Two! Thr", force: false).rest, " Thr")
        XCTAssertEqual(AssistantSpeech.take("你好。我们", force: false).speak, "你好。")
        XCTAssertEqual(AssistantSpeech.take("It costs 3.5", force: false).speak, "", "a decimal point is not an end")
        XCTAssertEqual(AssistantSpeech.take("Wait.", force: false).speak, "", "a final period may be a decimal; wait")
        XCTAssertEqual(AssistantSpeech.take("Line one\nLine", force: false).speak, "Line one\n")
        XCTAssertEqual(AssistantSpeech.take("tail", force: true).speak, "tail")
    }

    func testTakeNeverCutsInsideAnOpenCodeBlock() {
        let text = "Here it is.\n```\nlet a = 1.\nlet b = 2.\n"
        XCTAssertEqual(AssistantSpeech.take(text, force: false).speak, "Here it is.\n")
        let closed = text + "```\nDone. "
        XCTAssertEqual(AssistantSpeech.take(closed, force: false).speak, "Here it is.\n```\nlet a = 1.\nlet b = 2.\n```\nDone.")
    }

    func testStreamReadsEachPieceOnce() {
        var stream = AssistantSpeechStream()
        let id = UUID()
        XCTAssertNil(stream.feed(messageID: id, text: "Hel", finished: false))
        XCTAssertEqual(stream.feed(messageID: id, text: "Hello. Wor", finished: false), "Hello.")
        XCTAssertNil(stream.feed(messageID: id, text: "Hello. Wor", finished: false))
        XCTAssertEqual(stream.feed(messageID: id, text: "Hello. World", finished: true), " World")
        XCTAssertNil(stream.feed(messageID: id, text: "Hello. World", finished: true))
        let next = UUID()
        XCTAssertEqual(stream.feed(messageID: next, text: "New one. ", finished: false), "New one.")
    }

    func testSkipStartsAfterWhatIsThere() {
        var stream = AssistantSpeechStream()
        let id = UUID()
        stream.skip(messageID: id, text: "Already here. ")
        XCTAssertEqual(stream.feed(messageID: id, text: "Already here. And more. ", finished: false), "And more.")
    }
}
