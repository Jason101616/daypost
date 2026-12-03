import XCTest
@testable import OpenMinisProviders

/// Checks on the ported OpenMinis provider layer. No network and no Keychain.
final class PortTests: XCTestCase {
    func testExcludedSignInsRefuse() async {
        do {
            _ = try await ClaudeOAuthManager.shared.validAccessToken(instanceId: "x")
            XCTFail("this sign-in is not offered")
        } catch {
            XCTAssertTrue(error is SignInNotOffered)
        }
        do {
            _ = try await CodexOAuthManager.shared.validAccessToken(instanceId: "x")
            XCTFail("this sign-in is not offered")
        } catch {
            XCTAssertTrue(error is SignInNotOffered)
        }
        XCTAssertNil(GeminiOAuthManager.loadLegacyToken())
        XCTAssertFalse(CopilotConstants.isEnabled)
        XCTAssertEqual(ProviderCustomizationGenerated.anthropicOAuthIdentifierPrompt, "")
    }

    func testErrorsSayWhetherToRetry() {
        XCTAssertTrue(LLMError.transientError(message: "busy", statusCode: 529).isRetryable)
        XCTAssertFalse(LLMError.rateLimited.isRetryable)
        XCTAssertFalse(LLMError.invalidAPIKey().isRetryable)
        XCTAssertEqual(LLMError.invalidAPIKey().errorDescription, "Invalid API key")
    }

    func testOnlyAnthropicsOwnHostIsOfficial() {
        XCTAssertTrue(AnthropicProvider.isOfficialEndpoint("https://api.anthropic.com"))
        XCTAssertFalse(AnthropicProvider.isOfficialEndpoint("https://api.anthropic.com.example.org"))
    }

    func testAnUnknownProviderTypeSurvivesDecoding() throws {
        let instance = ProviderInstance(label: "Work", providerType: .openRouter, credentialType: .apiKey)
        let data = try JSONEncoder().encode(instance)
        XCTAssertEqual(try JSONDecoder().decode(ProviderInstance.self, from: data).providerType, .openRouter)
        XCTAssertEqual(ProviderType.decoded("from-a-newer-build"), .unsupported)
    }
}
