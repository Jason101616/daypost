import Foundation
@testable import LocalJournalCore
import XCTest

final class DiaryAIProviderShareTests: XCTestCase {
    func testExportCarriesNoKeyAndRoundTrips() throws {
        let share = DiaryAIProviderShare(provider: .custom, label: "My server", baseURL: "https://llm.example.test/v1",
                                         apiFormat: .responses, model: "llama3.2", models: ["deepseek-chat", "llama3.2"])
        let data = share.json()
        let dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in DiaryAIProviderShare.credentialKeys { XCTAssertNil(dict[key]) }
        XCTAssertEqual(dict["providerType"] as? String, "openAIResponses")
        XCTAssertEqual(dict["credentialType"] as? String, "apiKey")
        let back = try DiaryAIProviderShare.parse(data)
        XCTAssertEqual(back, share.withModels(["llama3.2", "deepseek-chat"]))
        XCTAssertFalse(back.droppedCredential)
        XCTAssertEqual(share.fileName, "My server.provider.json")
    }

    func testUpstreamFileImportsWithoutItsKey() throws {
        let upstream: [String: Any] = [
            "providerType": "openAI", "label": "Local", "credentialType": "apiKey",
            "customBaseURL": "http://192.168.1.2:11434/v1",
            "apiKey": Data("sk-secret".utf8).base64EncodedString(),
            "models": [["modelId": "qwen3", "displayName": "Qwen", "isHidden": false],
                       ["modelId": "hidden", "displayName": "H", "isHidden": true]],
        ]
        let share = try DiaryAIProviderShare.parse(JSONSerialization.data(withJSONObject: upstream))
        XCTAssertEqual(share.provider, .custom)
        XCTAssertEqual(share.apiFormat, .chatCompletions)
        XCTAssertEqual(share.models, ["qwen3"])
        XCTAssertEqual(share.model, "qwen3")
        XCTAssertTrue(share.droppedCredential)
        XCTAssertFalse(String(describing: share).contains("sk-secret"))
    }

    func testMapsUpstreamTypesAndRefusesVendorSignIns() throws {
        func parse(_ type: String, base: String? = nil) throws -> DiaryAIProviderShare {
            var dict: [String: Any] = ["providerType": type, "label": "", "credentialType": "oauth", "models": []]
            if let base { dict["customBaseURL"] = base }
            return try DiaryAIProviderShare.parse(JSONSerialization.data(withJSONObject: dict))
        }
        XCTAssertEqual(try parse("openAI").provider, .openAI)
        XCTAssertEqual(try parse("openAI", base: "https://api.openai.com/v1").provider, .openAI)
        XCTAssertEqual(try parse("kimiCode").provider, .kimi)
        XCTAssertEqual(try parse("anthropic").label, "Anthropic")
        XCTAssertThrowsError(try parse("githubCopilot")) {
            XCTAssertEqual($0 as? DiaryAIProviderShare.ImportError, .unsupported("githubCopilot"))
        }
        XCTAssertThrowsError(try DiaryAIProviderShare.parse(Data("{\"a\":1}".utf8)))
    }
}

private extension DiaryAIProviderShare {
    func withModels(_ models: [String]) -> DiaryAIProviderShare {
        var copy = self
        copy.models = models
        return copy
    }
}
