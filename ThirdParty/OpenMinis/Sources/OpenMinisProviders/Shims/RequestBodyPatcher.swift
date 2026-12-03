// Written for Daypost. Upstream patches request bodies (thinking budgets, tool
// cache control, sign-in identity) from inside OAuthHTTPClient, which is not
// ported. Daypost sends the body the provider client built, unchanged.
import Foundation

enum RequestBodyPatcher {
    static func injectToolsCacheControl(into request: NSMutableURLRequest) {}
    static func injectThinkingConfig(into request: NSMutableURLRequest) {}
    static func setToolResultImages(_ images: [String: (data: Data, mimeType: String)], requestToken: String) {}
    static func setRequestToken(_ token: String) {}
    static func setThinkingBudget(_ budget: Int) {}
    static func setThinkingEffort(_ effort: String?) {}
    static func setThinkingDisabled(modelId: String = "") {}
    static func setReasoningHistory(_ history: [String?]?, injectPlaceholder: Bool = false) {}
    static func applyOAuthBodyPatches(to request: NSMutableURLRequest) {}
    static func applyKeyAuthBodyPatches(to request: NSMutableURLRequest) {}
}
