#if os(macOS) && LOCALJOURNAL_LOCAL_BUILD
import Foundation
import Network

/// A short-lived HTTP callback bound exclusively to IPv4 loopback.
struct DiaryChatGPTLoopback {
    enum Event: Sendable {
        case ready(UInt16)
        case callback(URL)
    }

    static func events(state: @escaping @Sendable () -> String?) throws -> AsyncThrowingStream<Event, Error> {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "daypost.chatgpt.callback")
        return AsyncThrowingStream { continuation in
            continuation.onTermination = { _ in listener.cancel() }
            listener.stateUpdateHandler = { status in
                switch status {
                case .ready:
                    if let port = listener.port { continuation.yield(.ready(port.rawValue)) }
                case let .failed(error):
                    continuation.finish(throwing: error)
                case .cancelled:
                    continuation.finish()
                default:
                    break
                }
            }
            listener.newConnectionHandler = { connection in
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
                read(connection, received: Data()) { request in
                    let callback = callback(from: request, port: listener.port?.rawValue, state: state())
                    respond(connection, accepted: callback != nil)
                    if let callback {
                        continuation.yield(.callback(callback))
                        continuation.finish()
                    }
                }
            }
            listener.start(queue: queue)
        }
    }

    private static func read(
        _ connection: NWConnection, received: Data, complete: @escaping @Sendable (String) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { data, _, eof, error in
            let input = received + (data ?? Data())
            guard error == nil, input.count <= 16_384 else { connection.cancel(); return }
            if let end = input.range(of: Data("\r\n\r\n".utf8)) {
                complete(String(decoding: input[..<end.lowerBound], as: UTF8.self))
            } else if !eof {
                read(connection, received: input, complete: complete)
            } else {
                connection.cancel()
            }
        }
    }

    static func callback(from request: String, port: UInt16?, state: String?) -> URL? {
        guard let port, let state else { return nil }
        let lines = request.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        let expectedHost = "127.0.0.1:\(port)"
        let hosts = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard parts.count == 3, parts[0] == "GET", parts[2] == "HTTP/1.1",
              parts[1].hasPrefix("/auth/callback?"),
              hosts.count == 1,
              hosts[0].dropFirst(5).trimmingCharacters(in: .whitespaces) == expectedHost,
              let url = URL(string: "http://\(expectedHost)\(parts[1])"),
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              query.filter({ $0.name == "state" }).map(\.value) == [state]
        else { return nil }
        return url
    }

    private static func respond(_ connection: NWConnection, accepted: Bool) {
        let status = accepted ? "200 OK" : "400 Bad Request"
        let body = accepted ? "Return to Daypost to finish signing in." : "This authorization request is invalid."
        let reply = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
#endif
