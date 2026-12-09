// Written for Daypost. Every session the ported clients build goes through
// this URL protocol (installed by `OpenMinisTransport.prepare`), the way
// upstream routes Anthropic traffic through its own URL protocol. It:
//
// - refuses redirects of a request that carries a key (a redirect would carry
//   the key header to another address); other redirects go back to the
//   session, whose own delegate decides;
// - takes a Gemini key out of the URL and into `x-goog-api-key`;
// - for the one bridge call in flight, applies its request patch (headers,
//   body fields, timeout), keeps the raw reply, and keeps what a provider said
//   when it refused (status and body), which upstream reads from the capture
//   layer that is not ported;
// - drops the blocks before an Anthropic server-side fallback, which the
//   SwiftAnthropic decoder does not know.
import Foundation

/// Changes made to one connection's requests on the way out.
public struct OpenMinisRequestPatch: Equatable, Sendable {
    /// Set, replacing what the client set.
    public var headers: [String: String]
    /// A JSON object merged into the top level of the body: objects merge,
    /// anything else replaces.
    public var body: Data?

    public init(headers: [String: String] = [:], body: Data? = nil) {
        self.headers = headers
        self.body = body
    }

    public init(headers: [String: String] = [:], bodyFields: [String: Any]) {
        self.headers = headers
        body = bodyFields.isEmpty ? nil : try? JSONSerialization.data(withJSONObject: bodyFields, options: [.sortedKeys])
    }
}

/// The bridge call whose requests the gate patches and watches.
final class OpenMinisCall: @unchecked Sendable {
    let connection: OpenMinisConnection
    let timeout: TimeInterval?
    private let lock = NSLock()
    private var _status: Int?
    private var _body: Data?

    init(connection: OpenMinisConnection, timeout: TimeInterval?) {
        self.connection = connection
        self.timeout = timeout
    }

    /// The last answer: its status and body.
    var status: Int? { lock.withLock { _status } }
    var body: Data? { lock.withLock { _body } }

    func record(status: Int, body: Data) {
        lock.withLock {
            _status = status
            _body = body
        }
    }

    /// A request of this call names its model in the body or, for Gemini, in
    /// the path.
    func matches(_ request: URLRequest, body: [String: Any]?) -> Bool {
        if let model = body?["model"] as? String { return model == connection.model }
        let path = request.url?.path(percentEncoded: false) ?? ""
        return path.contains("/models/\(connection.model):")
    }

    // MARK: The call in flight

    private static let slot = NSLock()
    nonisolated(unsafe) private static var _current: OpenMinisCall?
    static var current: OpenMinisCall? {
        get { slot.withLock { _current } }
        set { slot.withLock { _current = newValue } }
    }
}

/// One bridge call at a time, so the gate knows whose request it is.
actor OpenMinisCallQueue {
    static let shared = OpenMinisCallQueue()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        if busy {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
        }
        return try await work()
    }
}

final class OpenMinisGate: URLProtocol, URLSessionDataDelegate, @unchecked Sendable {
    private static let handled = "OpenMinisGate.handled"

    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        return property(forKey: handled, in: request) == nil
    }

    override class func canInit(with task: URLSessionTask) -> Bool {
        task.currentRequest.map { canInit(with: $0) } ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var inner: URLSession?
    private var call: OpenMinisCall?
    private var carriesKey = false
    private var redirected = false
    private var response: HTTPURLResponse?
    private var buffer = Data()

    override func startLoading() {
        var outgoing = request
        // URLSession may hand a protocol the body as a stream, or only on the
        // task's original request.
        if outgoing.httpBody == nil {
            let stream = outgoing.httpBodyStream ?? task?.originalRequest?.httpBodyStream
            // Body and stream are one slot: clearing the stream clears the body.
            outgoing.httpBodyStream = nil
            if let body = task?.originalRequest?.httpBody {
                outgoing.httpBody = body
            } else if let stream {
                outgoing.httpBody = Self.read(stream)
            }
        }
        let body = outgoing.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let call = OpenMinisCall.current, call.matches(outgoing, body: body) {
            self.call = call
            Self.apply(call, to: &outgoing, body: body)
        }
        Self.moveGeminiKey(&outgoing, force: call?.connection.api == .gemini)
        carriesKey = call != nil || Self.carriesKey(outgoing)

        let marked = (outgoing as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.setProperty(true, forKey: Self.handled, in: marked)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        if !OpenMinisTransport.protocolClasses.isEmpty {
            configuration.protocolClasses = OpenMinisTransport.protocolClasses + (configuration.protocolClasses ?? [])
        }
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        inner = session
        session.dataTask(with: marked as URLRequest).resume()
    }

    override func stopLoading() {
        inner?.invalidateAndCancel()
        inner = nil
    }

    // MARK: Patching

    static func apply(_ call: OpenMinisCall, to request: inout URLRequest, body: [String: Any]?) {
        let patch = call.connection.patch
        for (name, value) in patch.headers { request.setValue(value, forHTTPHeaderField: name) }
        if let timeout = call.timeout { request.timeoutInterval = timeout }
        guard var body, let data = patch.body,
              let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return }
        merge(fields, into: &body)
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        request.setValue(nil, forHTTPHeaderField: "Content-Length")
    }

    static func merge(_ fields: [String: Any], into body: inout [String: Any]) {
        for (key, value) in fields {
            if let inner = value as? [String: Any], var existing = body[key] as? [String: Any] {
                merge(inner, into: &existing)
                body[key] = existing
            } else {
                body[key] = value
            }
        }
    }

    /// A key in a URL ends up in logs and proxies; a header does not.
    static func moveGeminiKey(_ request: inout URLRequest, force: Bool) {
        guard let url = request.url,
              force || url.host()?.lowercased() == "generativelanguage.googleapis.com",
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let key = components.queryItems?.first(where: { $0.name == "key" })?.value
        else { return }
        components.queryItems = components.queryItems?.filter { $0.name != "key" }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        guard let clean = components.url else { return }
        request.url = clean
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
    }

    /// A key in a header or the address.
    static func carriesKey(_ request: URLRequest) -> Bool {
        let headers = ["authorization", "x-api-key", "x-goog-api-key", "api-key", "proxy-authorization"]
        if headers.contains(where: { request.value(forHTTPHeaderField: $0) != nil }) { return true }
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        return query.contains { ["key", "api_key", "apikey", "access_token"].contains($0.name.lowercased()) }
    }

    /// After a server-side fallback only the blocks that follow it are the answer.
    static func droppingAnthropicFallback(_ data: Data) -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let last = content.lastIndex(where: { $0["type"] as? String == "fallback" })
        else { return data }
        json["content"] = Array(content[(last + 1)...])
        return (try? JSONSerialization.data(withJSONObject: json)) ?? data
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = stream.read(&chunk, maxLength: chunk.count)
            guard count > 0 else { break }
            data.append(chunk, count: count)
        }
        return data
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
        guard !carriesKey else { return }
        // Hand the redirect to the session that asked; its delegate decides,
        // and the new request comes back through the gate.
        let next = (request as NSURLRequest).mutableCopy() as! NSMutableURLRequest
        URLProtocol.removeProperty(forKey: Self.handled, in: next)
        redirected = true
        client?.urlProtocol(self, wasRedirectedTo: next as URLRequest, redirectResponse: response)
        task.cancel()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        self.response = response as? HTTPURLResponse
        // The bridge's own calls are read whole; anything else streams through.
        if call == nil, !redirected { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if call == nil { client?.urlProtocol(self, didLoad: data) } else { buffer.append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer {
            session.finishTasksAndInvalidate()
            inner = nil
        }
        // The session is already following the redirect on its own terms.
        if redirected { return }
        if let error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        // A refused redirect can end a task with nothing to hand on.
        guard let response else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        if let call {
            call.record(status: response.statusCode, body: buffer)
            let data = call.connection.api == .anthropic ? Self.droppingAnthropicFallback(buffer) : buffer
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
}
