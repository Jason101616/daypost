import Foundation

public enum TripLinkError: Error, Equatable, Sendable {
    case notALink
    /// The site asked for a sign-in or refused an app.
    case blocked
    /// The page loaded but held no guide text, usually because it needs
    /// JavaScript or the guide is in its pictures.
    case noText
    case offline
    case failed
}

public struct TripLinkPage: Equatable, Sendable {
    public var title: String
    public var text: String
}

/// Reads the text of a pasted page. It never signs in, keeps no cookies and
/// caches nothing; a page that needs any of that is reported as blocked.
public struct TripLinkReader: Sendable {
    private static let maxBytes = 3_000_000
    private static let minimumCharacters = 200

    private let session: URLSession

    public init(session: URLSession = TripLinkReader.cookielessSession) {
        self.session = session
    }

    public static let cookielessSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// The link in a paste that is mostly a link, such as an app's share text.
    /// A long text that merely mentions a link is read as text.
    public static func link(in pasted: String) -> URL? {
        let trimmed = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue),
              let match = detector.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let url = match.url, let range = Range(match.range, in: trimmed),
              trimmed.count - trimmed[range].count <= 200,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme == "http" || components.scheme == "https",
              components.host?.contains(".") == true
        else { return nil }
        components.scheme = "https"
        components.user = nil
        components.password = nil
        return components.url
    }

    public func read(_ url: URL) async throws -> TripLinkPage {
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("text/html,application/xhtml+xml,text/plain", forHTTPHeaderField: "accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            switch error.code {
            case .cancelled: throw CancellationError()
            case .notConnectedToInternet, .dataNotAllowed, .networkConnectionLost: throw TripLinkError.offline
            default: throw TripLinkError.failed
            }
        }
        guard let http = response as? HTTPURLResponse else { throw TripLinkError.failed }
        if [401, 403, 429, 451].contains(http.statusCode) { throw TripLinkError.blocked }
        guard (200..<300).contains(http.statusCode) else { throw TripLinkError.failed }
        if Self.isSignInAddress(http.url ?? url) { throw TripLinkError.blocked }
        let type = http.mimeType ?? "text/html"
        guard type.hasPrefix("text/") || type.contains("html") else { throw TripLinkError.noText }
        let body = data.prefix(Self.maxBytes)
        let html = String(data: body, encoding: .utf8)
            ?? String(data: body, encoding: Self.gb18030)
            ?? String(decoding: body, as: UTF8.self)
        return try Self.page(fromHTML: html)
    }

    private static let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
        CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
    ))

    static func isSignInAddress(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        return ["/login", "/signin", "/sign-in", "/passport", "/captcha", "/website-login"]
            .contains { path.contains($0) }
    }

    static func page(fromHTML html: String) throws -> TripLinkPage {
        let title = meta(html, "og:title") ?? firstMatch(html, "<title[^>]*>(.*?)</title>") ?? ""
        let summary = meta(html, "og:description") ?? meta(html, "description") ?? ""
        var body = html
        for tag in ["script", "style", "noscript", "svg", "head", "nav", "footer"] {
            body = replace(body, "<\(tag)\\b[^>]*>.*?</\(tag)>", with: " ")
        }
        body = replace(body, "<!--.*?-->", with: " ")
        body = replace(body, "</(p|div|li|h[1-6]|tr|section|article)>|<br\\s*/?>", with: "\n")
        body = replace(body, "<[^>]+>", with: " ")
        let lines = decode(body).split(separator: "\n").map {
            $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }.filter { !$0.isEmpty }
        var text = lines.joined(separator: "\n")
        let description = decode(summary).trimmingCharacters(in: .whitespacesAndNewlines)
        if !description.isEmpty, !text.contains(description) { text = description + "\n" + text }
        let lower = text.lowercased()
        let asksToSignIn = ["log in", "sign in", "登录", "登入", "ログイン"].contains { lower.contains($0) }
        // CJK says in 200 characters what English says in several hundred.
        if asksToSignIn, text.count < 600 { throw TripLinkError.blocked }
        guard text.count >= minimumCharacters else { throw TripLinkError.noText }
        return TripLinkPage(
            title: decode(title).trimmingCharacters(in: .whitespacesAndNewlines),
            text: text
        )
    }

    private static func meta(_ html: String, _ name: String) -> String? {
        let key = NSRegularExpression.escapedPattern(for: name)
        let attribute = "(?:property|name)=[\"']\(key)[\"']"
        return firstMatch(html, "<meta[^>]*\(attribute)[^>]*content=\"([^\"]*)\"")
            ?? firstMatch(html, "<meta[^>]*content=\"([^\"]*)\"[^>]*\(attribute)")
    }

    private static func expression(_ pattern: String) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static func firstMatch(_ text: String, _ pattern: String) -> String? {
        guard let match = expression(pattern)?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func replace(_ text: String, _ pattern: String, with replacement: String) -> String {
        expression(pattern)?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement
        ) ?? text
    }

    private static func decode(_ text: String) -> String {
        var result = text
        if let numeric = expression("&#(x?)([0-9a-f]+);") {
            let matches = numeric.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let whole = Range(match.range, in: result),
                      let hex = Range(match.range(at: 1), in: result),
                      let digits = Range(match.range(at: 2), in: result),
                      let value = UInt32(result[digits], radix: result[hex].isEmpty ? 10 : 16),
                      let scalar = Unicode.Scalar(value) else { continue }
                result.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        // `&amp;` last, so "&amp;lt;" stays the text "&lt;".
        for (entity, character) in [
            ("&nbsp;", " "), ("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&"),
        ] {
            result = result.replacingOccurrences(of: entity, with: character)
        }
        return result
    }
}
