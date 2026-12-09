// Written for Daypost. Enough MIME to read real mail: folded headers,
// RFC 2047 encoded words, multipart, base64 and quoted-printable, any charset
// CoreFoundation knows (GBK, Big5, Shift_JIS…). Text is preferred over HTML.
import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

public struct MailMessage: Equatable, Sendable {
    public var headers: [(name: String, value: String)]
    public var text: String
    public var attachmentNames: [String]

    public static func == (lhs: MailMessage, rhs: MailMessage) -> Bool {
        lhs.text == rhs.text && lhs.attachmentNames == rhs.attachmentNames
            && lhs.headers.map { "\($0.name):\($0.value)" } == rhs.headers.map { "\($0.name):\($0.value)" }
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public var subject: String { header("Subject") ?? "" }
    public var from: String { header("From") ?? "" }
    public var date: String { header("Date") ?? "" }
    public var messageID: String? { header("Message-ID") }
    public var replyTo: String { header("Reply-To") ?? from }

    public init(raw: Data) {
        let (headers, body) = Self.split(raw)
        self.headers = headers
        var names: [String] = []
        let part = Self.bestText(headers: headers, body: body, attachments: &names)
        self.text = part
        self.attachmentNames = names
    }

    /// Headers only (a `BODY.PEEK[HEADER.FIELDS …]` fetch).
    public static func headers(from raw: Data) -> [(name: String, value: String)] {
        split(raw).headers
    }

    // MARK: - Parsing

    static func split(_ raw: Data) -> (headers: [(name: String, value: String)], body: Data) {
        let separators = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)]
        var headerData = raw
        var body = Data()
        for separator in separators {
            if let range = raw.range(of: separator) {
                headerData = raw.subdata(in: raw.startIndex..<range.lowerBound)
                body = raw.subdata(in: range.upperBound..<raw.endIndex)
                break
            }
        }
        // Headers are ASCII in theory; some servers send raw UTF-8.
        let headerText = String(data: headerData, encoding: .utf8) ?? String(decoding: headerData, as: UTF8.self)
        var headers: [(name: String, value: String)] = []
        for line in headerText.components(separatedBy: .newlines) where !line.isEmpty {
            if line.first == " " || line.first == "\t", !headers.isEmpty {
                headers[headers.count - 1].value += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                headers.append((String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
            }
        }
        headers = headers.map { ($0.name, decodeWords($0.value)) }
        return (headers, body)
    }

    private static func value(_ headers: [(name: String, value: String)], _ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// `text/plain; charset="gbk"` → ("text/plain", ["charset": "gbk"]).
    static func contentType(_ header: String?) -> (type: String, params: [String: String]) {
        guard let header else { return ("text/plain", [:]) }
        let pieces = header.split(separator: ";", omittingEmptySubsequences: true)
        let type = pieces.first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain"
        var params: [String: String] = [:]
        for piece in pieces.dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            params[key] = pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return (type, params)
    }

    private static func bestText(headers: [(name: String, value: String)], body: Data, attachments: inout [String]) -> String {
        let (type, params) = contentType(value(headers, "Content-Type"))
        let disposition = contentType(value(headers, "Content-Disposition"))
        if let name = disposition.params["filename"] ?? params["name"], disposition.type == "attachment" || !type.hasPrefix("text/") && !type.hasPrefix("multipart/") {
            attachments.append(decodeWords(name))
            return ""
        }
        if type.hasPrefix("multipart/"), let boundary = params["boundary"] {
            let parts = splitMultipart(body, boundary: boundary).map { split($0) }
            var plain: String?
            var html: String?
            var nested: [String] = []
            for (partHeaders, partBody) in parts {
                let partType = contentType(value(partHeaders, "Content-Type")).type
                let text = bestText(headers: partHeaders, body: partBody, attachments: &attachments)
                guard !text.isEmpty else { continue }
                if partType == "text/plain", plain == nil { plain = text }
                else if partType == "text/html", html == nil { html = text }
                else if partType.hasPrefix("multipart/") { nested.append(text) }
            }
            if type == "multipart/alternative" { return plain ?? html ?? nested.first ?? "" }
            return ([plain ?? html].compactMap { $0 } + nested).joined(separator: "\n\n")
        }
        guard type.hasPrefix("text/") else { return "" }
        let decoded = decodeTransfer(body, encoding: value(headers, "Content-Transfer-Encoding"))
        let text = string(decoded, charset: params["charset"])
        return type == "text/html" ? WebFetchTool.readableText(fromHTML: text) : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func splitMultipart(_ body: Data, boundary: String) -> [Data] {
        let marker = Data("--\(boundary)".utf8)
        var parts: [Data] = []
        var searchStart = body.startIndex
        var ranges: [Range<Data.Index>] = []
        while let range = body.range(of: marker, in: searchStart..<body.endIndex) {
            ranges.append(range)
            searchStart = range.upperBound
        }
        for (index, range) in ranges.enumerated() where index + 1 < ranges.count {
            var part = body.subdata(in: range.upperBound..<ranges[index + 1].lowerBound)
            // Drop the line break after the marker and the one before the next.
            while let first = part.first, first == 0x0D || first == 0x0A { part.removeFirst() }
            while let last = part.last, last == 0x0D || last == 0x0A { part.removeLast() }
            parts.append(part)
        }
        return parts
    }

    static func decodeTransfer(_ body: Data, encoding: String?) -> Data {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            let cleaned = String(decoding: body, as: UTF8.self).components(separatedBy: .whitespacesAndNewlines).joined()
            return Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) ?? body
        case "quoted-printable":
            return quotedPrintable(body, underscoreIsSpace: false)
        default:
            return body
        }
    }

    static func quotedPrintable(_ data: Data, underscoreIsSpace: Bool) -> Data {
        var out = Data()
        let bytes = [UInt8](data)
        var i = 0
        func hex(_ b: UInt8) -> UInt8? {
            switch b {
            case 0x30...0x39: return b - 0x30
            case 0x41...0x46: return b - 0x41 + 10
            case 0x61...0x66: return b - 0x61 + 10
            default: return nil
            }
        }
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x3D { // =
                if i + 1 < bytes.count, bytes[i + 1] == 0x0A { i += 2; continue }
                if i + 2 < bytes.count, bytes[i + 1] == 0x0D, bytes[i + 2] == 0x0A { i += 3; continue }
                if i + 2 < bytes.count, let h = hex(bytes[i + 1]), let l = hex(bytes[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
            }
            out.append(underscoreIsSpace && b == 0x5F ? 0x20 : b)
            i += 1
        }
        return out
    }

    static func string(_ data: Data, charset: String?) -> String {
        if let charset, let encoding = encoding(for: charset), let text = String(data: data, encoding: encoding) {
            return text
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func encoding(for charset: String) -> String.Encoding? {
        var name = charset.lowercased()
        if name == "gb2312" || name == "gbk" { name = "gb18030" }
        let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// RFC 2047: `=?UTF-8?B?…?=` and `=?gbk?Q?…?=`; adjacent words join without the space between them.
    static func decodeWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = "=\\?([^?]+)\\?([bBqQ])\\?([^?]*)\\?="
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let ns = value as NSString
        var result = ""
        var last = 0
        var previousWasWord = false
        for match in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            let between = ns.substring(with: NSRange(location: last, length: match.range.location - last))
            if !(previousWasWord && between.trimmingCharacters(in: .whitespaces).isEmpty) { result += between }
            let charset = ns.substring(with: match.range(at: 1))
            let mode = ns.substring(with: match.range(at: 2)).uppercased()
            let payload = ns.substring(with: match.range(at: 3))
            let data = mode == "B"
                ? Data(base64Encoded: payload, options: .ignoreUnknownCharacters) ?? Data()
                : quotedPrintable(Data(payload.utf8), underscoreIsSpace: true)
            result += string(data, charset: charset)
            last = match.range.location + match.range.length
            previousWasWord = true
        }
        result += ns.substring(from: last)
        return result
    }
}
