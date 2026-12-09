import XCTest
@testable import OpenMinisProviders

/// Upstream's voice vendors behind Daypost's choice; no network.
final class VoiceVendorTests: XCTestCase {
    private func service(_ vendor: String?, key: String? = "sk-test", baseURL: String? = nil, model: String? = nil, voice: String? = nil) -> AssistantVoiceService {
        let keys = AssistantVoiceKeys(inMemory: true)
        if let vendor { keys.setKey(key, vendor) }
        return AssistantVoiceService(config: AssistantVoiceOutputConfig(vendor: vendor, baseURL: baseURL, model: model, voice: voice), keys: keys)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    func testEveryVendorBuildsAProviderThatSpeaks() {
        for vendor in AssistantVoiceVendors.all {
            let key = vendor.id == "xunfei" ? "app;key;secret" : "k"
            let provider = AssistantVoiceVendors.provider(vendor: vendor.id, baseURL: nil, apiKey: key)
            XCTAssertNotNil(provider, vendor.id)
            XCTAssertTrue(provider?.supportsVoiceOutput ?? false, vendor.id)
            XCTAssertNotNil(AssistantVoiceVendors.defaults(vendor.id), vendor.id)
        }
        XCTAssertNil(AssistantVoiceVendors.provider(vendor: "xunfei", baseURL: nil, apiKey: "only-one"), "upstream needs appId;apiKey;apiSecret")
        XCTAssertNil(AssistantVoiceVendors.provider(vendor: "groq", baseURL: nil, apiKey: "k"))
    }

    func testOpenAIRequest() throws {
        let request = try service("openai", voice: "nova").urlRequest("Hello", speed: 1.25)
        XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/audio/speech")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
        let json = try body(request)
        XCTAssertEqual(json["input"] as? String, "Hello")
        XCTAssertEqual(json["voice"] as? String, "nova")
        XCTAssertEqual(json["model"] as? String, "tts-1")
        XCTAssertEqual((json["speed"] as? NSNumber)?.floatValue, 1.25)
        XCTAssertNil(try self.body(service("openai").urlRequest("Hi", speed: 1))["speed"], "1× sends no speed")
    }

    func testAListedVoiceGoesInItsVendorsField() {
        XCTAssertEqual(service("deepgram", voice: "aura-luna-en").request("Hi", speed: 1).model, "aura-luna-en")
        XCTAssertNil(service("deepgram", voice: "aura-luna-en").request("Hi", speed: 1).voice)
        XCTAssertEqual(service("azure-tts", voice: "en-US-JennyNeural").request("Hi", speed: 1).voice, "en-US-JennyNeural")
        XCTAssertEqual(service("deepgram", voice: "custom-voice").request("Hi", speed: 1).voice, "custom-voice", "a typed voice stays a voice")
    }

    func testCustomBaseURL() throws {
        // ElevenLabs and Deepgram send their own requests in synthesize, so
        // only the OpenAI-style path is checked here.
        let custom = try service("openai", baseURL: "https://proxy.example.com/v1").urlRequest("Hi", speed: 1)
        XCTAssertEqual(custom.url?.absoluteString, "https://proxy.example.com/v1/audio/speech", "upstream drops the repeated /v1")
    }

    func testFailures() {
        XCTAssertThrowsError(try service(nil).urlRequest("Hi", speed: 1)) { XCTAssertEqual($0 as? AssistantVoiceService.Failure, .systemVoice) }
        XCTAssertThrowsError(try service("openai", key: nil).urlRequest("Hi", speed: 1)) { XCTAssertEqual($0 as? AssistantVoiceService.Failure, .needsKey("openai")) }
        XCTAssertThrowsError(try service("xunfei", key: "one").urlRequest("Hi", speed: 1)) { XCTAssertEqual($0 as? AssistantVoiceService.Failure, .unsupported("xunfei")) }
    }

    func testKeysAreKeptPerVendor() {
        let keys = AssistantVoiceKeys(inMemory: true)
        keys.setKey(" a ", "openai")
        keys.setKey("b", "elevenlabs")
        XCTAssertEqual(keys.key("openai"), "a")
        keys.setKey("", "openai")
        XCTAssertNil(keys.key("openai"))
        XCTAssertEqual(keys.key("elevenlabs"), "b")
    }
}
