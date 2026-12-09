// Written for Daypost. Stand-ins for OpenMinis app services the provider code
// calls. Logging and request capture are deliberately empty: Daypost keeps no
// copy of a request, a response or a key.
import Foundation

/// Upstream's localized lookup, from the app's string catalog (upstream's
/// translations where the English is the same); the key itself otherwise.
func AppLocalized(_ key: String, comment: String = "") -> String {
    Bundle.main.localizedString(forKey: key, value: key, table: nil)
}

struct AppLogger: Sendable {
    init(category: String) {}
    func debug(_ message: @autoclosure () -> String) {}
    func info(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
    func error(_ message: @autoclosure () -> String) {}
}

final class AgentRequestTrace: Sendable {
    static let shared = AgentRequestTrace()
    func step(_ name: String, detail: String = "") {}
    func finish(error: String? = nil) {}
}

final class LastAPIRequestBody: Sendable {
    static let shared = LastAPIRequestBody()
    func set(_ body: String, provider: String) {}
    func setRequestMeta(url: String, method: String, headers: [String: String]?) {}
    func setHTTPResponse(statusCode: Int, headers: [String: String]?) {}
    func appendResponseBody(_ text: String) {}
}

enum MinisUserAgent {
    static let `default` = "Daypost"
}

/// Upstream's V3 sync bootstrap; Daypost has no sync of provider settings.
enum ProviderV3Bootstrap {
    static let isEnabled = false
}

/// Empty on purpose: Daypost does not sign in as another company's app.
enum ProviderCustomizationGenerated {
    static let anthropicOAuthIdentifierPrompt = ""
}
