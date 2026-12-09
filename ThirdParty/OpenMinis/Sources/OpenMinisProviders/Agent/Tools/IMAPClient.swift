// Written for Daypost. A small, read-only IMAP4rev1 client for the user's own
// account (app password): EXAMINE never changes a mailbox and BODY.PEEK never
// marks a message read. TLS only.
import Foundation
#if canImport(Network)
import Network
#endif

public struct MailAccount: Codable, Equatable, Sendable {
    public var host: String
    public var port: Int
    public var username: String
    /// Shown as the sender of reply drafts.
    public var address: String

    public init(host: String, port: Int = 993, username: String, address: String? = nil) {
        self.host = host
        self.port = port
        self.username = username
        self.address = address ?? username
    }

    /// Hosts of well-known providers, from an address. Nil when unknown.
    public static func suggestedHost(for address: String) -> String? {
        let domain = address.split(separator: "@").last.map { $0.lowercased() } ?? ""
        switch domain {
        case "gmail.com", "googlemail.com": return "imap.gmail.com"
        case "icloud.com", "me.com", "mac.com": return "imap.mail.me.com"
        case "outlook.com", "hotmail.com", "live.com", "msn.com": return "outlook.office365.com"
        case "yahoo.com": return "imap.mail.yahoo.com"
        case "fastmail.com", "fastmail.fm": return "imap.fastmail.com"
        case "qq.com", "foxmail.com": return "imap.qq.com"
        case "163.com": return "imap.163.com"
        case "126.com": return "imap.126.com"
        default: return nil
        }
    }
}

public enum IMAPError: Error, Equatable, LocalizedError {
    case closed
    case refused(String)
    case malformed
    case tooLarge

    public var errorDescription: String? {
        switch self {
        case .closed: return "The mail server closed the connection."
        case .refused(let text): return "The mail server said: \(text)"
        case .malformed: return "The mail server sent something unexpected."
        case .tooLarge: return "The message is too large."
        }
    }
}

/// Bytes to and from the server. Tests replace it with a script.
public protocol IMAPConnection: AnyObject, Sendable {
    func send(_ data: Data) async throws
    /// Some bytes; empty when the server closed the connection.
    func receive() async throws -> Data
    func close()
}

/// One response line, with any literals (`{n}` blocks) pulled out in order.
struct IMAPLine: Equatable {
    var text: String
    var literals: [Data]
}

enum IMAPArgument {
    case atom(String)
    case string(String)
}

final class IMAPSession {
    static let maxLiteral = 4_000_000

    private let connection: any IMAPConnection
    private var buffer = Data()
    private var tagCounter = 0

    init(connection: any IMAPConnection) {
        self.connection = connection
    }

    func greeting() async throws {
        let line = try await readLine()
        guard line.text.hasPrefix("* OK") || line.text.hasPrefix("* PREAUTH") else {
            throw IMAPError.refused(line.text)
        }
    }

    func login(_ username: String, _ password: String) async throws {
        _ = try await command([.atom("LOGIN"), .string(username), .string(password)])
    }

    /// Read-only select; returns the number of messages.
    @discardableResult
    func examine(_ mailbox: String) async throws -> Int {
        let lines = try await command([.atom("EXAMINE"), .string(mailbox)])
        for line in lines {
            let parts = line.text.split(separator: " ")
            if parts.count >= 3, parts[2] == "EXISTS", let count = Int(parts[1]) { return count }
        }
        return 0
    }

    func search(_ criteria: [IMAPArgument]) async throws -> [Int] {
        let needsCharset = criteria.contains { if case .string(let s) = $0 { return !s.canBeConverted(to: .ascii) } else { return false } }
        var args: [IMAPArgument] = [.atom("UID"), .atom("SEARCH")]
        if needsCharset { args += [.atom("CHARSET"), .atom("UTF-8")] }
        let lines = try await command(args + criteria)
        return lines.filter { $0.text.hasPrefix("* SEARCH") }
            .flatMap { $0.text.dropFirst("* SEARCH".count).split(separator: " ").compactMap { Int($0) } }
    }

    /// `(uid, literal)` for each message, in the server's order.
    func fetch(uids: [Int], item: String) async throws -> [(uid: Int, data: Data)] {
        guard !uids.isEmpty else { return [] }
        let set = uids.map(String.init).joined(separator: ",")
        let lines = try await command([.atom("UID"), .atom("FETCH"), .atom(set), .atom("(UID \(item))")])
        return lines.compactMap { line in
            guard line.text.contains("FETCH"),
                  let range = line.text.range(of: "UID (\\d+)", options: .regularExpression),
                  let uid = Int(line.text[range].dropFirst(4)) else { return nil }
            return (uid, line.literals.first ?? Data())
        }
    }

    func logout() async {
        _ = try? await command([.atom("LOGOUT")])
        connection.close()
    }

    // MARK: - Commands

    /// Sends a tagged command and returns the untagged lines before its OK.
    func command(_ arguments: [IMAPArgument]) async throws -> [IMAPLine] {
        tagCounter += 1
        let tag = "D\(tagCounter)"
        var pending = Data("\(tag)".utf8)
        for argument in arguments {
            pending.append(Data(" ".utf8))
            switch argument {
            case .atom(let atom):
                pending.append(Data(atom.utf8))
            case .string(let string):
                if string.canBeConverted(to: .ascii), !string.contains(where: { $0 == "\r" || $0 == "\n" }) {
                    let escaped = string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                    pending.append(Data("\"\(escaped)\"".utf8))
                } else {
                    // A literal: announce it, wait for the go-ahead, then send.
                    let bytes = Data(string.utf8)
                    pending.append(Data("{\(bytes.count)}\r\n".utf8))
                    try await connection.send(pending)
                    pending = Data()
                    let reply = try await readLine()
                    guard reply.text.hasPrefix("+") else { throw IMAPError.refused(reply.text) }
                    pending.append(bytes)
                }
            }
        }
        pending.append(Data("\r\n".utf8))
        try await connection.send(pending)

        var untagged: [IMAPLine] = []
        while true {
            let line = try await readLine()
            if line.text.hasPrefix(tag + " ") {
                let status = line.text.dropFirst(tag.count + 1)
                if status.hasPrefix("OK") { return untagged }
                throw IMAPError.refused(String(status.dropFirst(3)))
            }
            if line.text.hasPrefix("* BYE"), arguments.first.map({ if case .atom("LOGOUT") = $0 { return false } else { return true } }) ?? true {
                throw IMAPError.refused(line.text)
            }
            untagged.append(line)
        }
    }

    // MARK: - Reading

    func readLine() async throws -> IMAPLine {
        var text = ""
        var literals: [Data] = []
        while true {
            let raw = try await readRawLine()
            let piece = String(decoding: raw, as: UTF8.self)
            if let match = piece.range(of: "\\{(\\d+)\\}$", options: .regularExpression),
               let count = Int(piece[match].dropFirst().dropLast()) {
                guard count <= Self.maxLiteral else { throw IMAPError.tooLarge }
                text += piece
                literals.append(try await readBytes(count))
                continue
            }
            text += piece
            return IMAPLine(text: text, literals: literals)
        }
    }

    private func readRawLine() async throws -> Data {
        while true {
            if let range = buffer.range(of: Data("\r\n".utf8)) {
                let line = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                buffer.removeSubrange(buffer.startIndex..<range.upperBound)
                return line
            }
            guard buffer.count < Self.maxLiteral else { throw IMAPError.tooLarge }
            try await fill()
        }
    }

    private func readBytes(_ count: Int) async throws -> Data {
        while buffer.count < count { try await fill() }
        let bytes = buffer.prefix(count)
        buffer.removeFirst(count)
        return Data(bytes)
    }

    private func fill() async throws {
        let more = try await connection.receive()
        guard !more.isEmpty else { throw IMAPError.closed }
        buffer.append(more)
    }
}

// MARK: - TLS connection

#if canImport(Network)
public final class TLSIMAPConnection: IMAPConnection, @unchecked Sendable {
    private let connection: NWConnection

    private init(connection: NWConnection) {
        self.connection = connection
    }

    public static func open(host: String, port: Int) async throws -> TLSIMAPConnection {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw IMAPError.malformed }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 20
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp))
        let opened = TLSIMAPConnection(connection: connection)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error), .waiting(let error):
                    if once.claim() {
                        connection.cancel()
                        continuation.resume(throwing: error)
                    }
                case .cancelled:
                    if once.claim() { continuation.resume(throwing: IMAPError.closed) }
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "daypost.imap"))
        }
        return opened
    }

    public func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    public func receive() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let error { return continuation.resume(throwing: error) }
                if let data, !data.isEmpty { return continuation.resume(returning: data) }
                continuation.resume(returning: isComplete ? Data() : Data())
            }
        }
    }

    public func close() {
        connection.cancel()
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
#endif
