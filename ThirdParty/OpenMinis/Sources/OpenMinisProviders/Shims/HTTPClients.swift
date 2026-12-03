// Written for Daypost. Upstream's Anthropic transports live in the file that
// also signs in as Claude Code, which is not ported. These forward to
// SwiftAnthropic's own URLSession adapter on a session that keeps no cache,
// cookies or credentials. Known gap: upstream's "dual auth" for relays also
// sends the key as a bearer token; this does not.
import Foundation
import SwiftAnthropic

class PlainHTTPClient: HTTPClient {
    private let inner: URLSessionHTTPClientAdapter

    init(customUserAgent: String? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        OpenMinisTransport.prepare(configuration)
        if let customUserAgent { configuration.httpAdditionalHeaders = ["User-Agent": customUserAgent] }
        inner = URLSessionHTTPClientAdapter(urlSession: URLSession(configuration: configuration))
    }

    func data(for request: HTTPRequest) async throws -> (Data, HTTPResponse) {
        try await inner.data(for: request)
    }

    func bytes(for request: HTTPRequest) async throws -> (HTTPByteStream, HTTPResponse) {
        try await inner.bytes(for: request)
    }
}

final class EagerStreamingHTTPClient: PlainHTTPClient {}
final class DualAuthHTTPClient: PlainHTTPClient {}

/// Only the excluded sign-in asks for this one, so it refuses every request.
final class OAuthHTTPClient: HTTPClient {
    init(tokenProvider: @escaping @Sendable () async throws -> String, quotaInstanceId: String? = nil) {}

    func data(for request: HTTPRequest) async throws -> (Data, HTTPResponse) { throw SignInNotOffered() }
    func bytes(for request: HTTPRequest) async throws -> (HTTPByteStream, HTTPResponse) { throw SignInNotOffered() }
}

/// Upstream reads the full error body its URL protocol captured; the plain
/// transport captures none, so the SDK's own description is used.
final class LastAPIErrorBody: Sendable {
    static let shared = LastAPIErrorBody()
    func takeWithStatus() -> (body: String?, statusCode: Int?) { (nil, nil) }
    func take() -> String? { nil }
}

enum QuotaObservationSink {
    static func recordCodexResponse(instanceId: String?, response: HTTPURLResponse) {}
}
