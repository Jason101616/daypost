import XCTest
@testable import OpenMinisProviders
import CoreText
import ImageIO
import UniformTypeIdentifiers

final class WebFetchToolTests: XCTestCase {
    override class func setUp() {
        OpenMinisTransport.protocolClasses = [Stub.self]
    }

    func testLocalAndPlainAddressesAreRefused() {
        for raw in ["http://example.com", "https://localhost/x", "https://192.168.1.1", "https://10.0.0.2/a",
                    "https://[::1]/", "https://printer.local", "https://router", "https://u:p@example.com", "https://172.20.0.1"] {
            XCTAssertNotNil(WebFetchTool.refusal(for: URL(string: raw)!), raw)
        }
        for raw in ["https://example.com/page", "https://8.8.8.8/", "https://172.32.0.1"] {
            XCTAssertNil(WebFetchTool.refusal(for: URL(string: raw)!), raw)
        }
    }

    func testAPageComesBackAsText() async throws {
        Stub.answer = { _ in
            (200, "<html><head><title>Kyoto &amp; Nara</title><style>p{}</style></head><body><script>evil()</script><p>Day&nbsp;one</p><ul><li>Fushimi</li><li>Gion &#x4EAC;</li></ul></body></html>")
        }
        let output = try await WebFetchTool().run(AssistantArguments(["url": "https://example.com/trip"]))
        XCTAssertFalse(output.isError)
        XCTAssertTrue(output.text.contains("Title: Kyoto & Nara"), output.text)
        XCTAssertTrue(output.text.contains("Day one"))
        XCTAssertTrue(output.text.contains("• Gion 京"))
        XCTAssertFalse(output.text.contains("evil"))
    }

    func testErrorsAndCaps() async throws {
        Stub.answer = { _ in (404, "") }
        let missing = try await WebFetchTool().run(AssistantArguments(["url": "https://example.com/none"]))
        XCTAssertTrue(missing.isError)

        Stub.answer = { _ in (200, String(repeating: "a", count: 5000)) }
        let capped = try await WebFetchTool().run(AssistantArguments(["url": "https://example.com/long", "max_chars": 600]))
        XCTAssertTrue(capped.text.contains("cut at 600"))
    }
}

final class MailToolsTests: XCTestCase {
    private static let gbkSubject: String = {
        let gbk = MailMessage.encoding(for: "gbk")!
        return "=?GBK?B?" + "周末聚会".data(using: gbk)!.base64EncodedString() + "?="
    }()

    private static let raw = """
    From: =?UTF-8?Q?Li_Wei?= <li@example.com>\r
    To: me@example.com\r
    Subject: \(gbkSubject)\r
    Date: Thu, 3 Dec 2026 09:00:00 +0800\r
    Message-ID: <abc@example.com>\r
    Content-Type: multipart/mixed; boundary="outer"\r
    \r
    --outer\r
    Content-Type: multipart/alternative; boundary="alt"\r
    \r
    --alt\r
    Content-Type: text/plain; charset=utf-8\r
    Content-Transfer-Encoding: quoted-printable\r
    \r
    See you Saturday =E2=80=94 bring the=\r
     photos.\r
    --alt\r
    Content-Type: text/html; charset=utf-8\r
    \r
    <p>HTML version</p>\r
    --alt--\r
    --outer\r
    Content-Type: application/pdf; name="plan.pdf"\r
    Content-Disposition: attachment; filename="plan.pdf"\r
    Content-Transfer-Encoding: base64\r
    \r
    JVBERi0=\r
    --outer--\r

    """

    func testMIMEIsDecoded() {
        let message = MailMessage(raw: Data(Self.raw.utf8))
        XCTAssertEqual(message.subject, "周末聚会")
        XCTAssertEqual(message.from, "Li Wei <li@example.com>")
        XCTAssertEqual(message.text, "See you Saturday — bring the photos.")
        XCTAssertEqual(message.attachmentNames, ["plan.pdf"])
        XCTAssertEqual(message.messageID, "<abc@example.com>")
    }

    private func access(_ server: FakeIMAPServer, composed: DraftBox = DraftBox()) -> MailAccess {
        MailAccess(
            account: MailAccount(host: "imap.example.com", username: "me@example.com"),
            password: { "app-password" },
            connect: { _ in server },
            compose: { draft in composed.drafts.append(draft); return true }
        )
    }

    func testSearchIsReadOnlyAndNewestFirst() async throws {
        let server = FakeIMAPServer(messages: [7: Self.raw, 9: Self.raw])
        let tools = MailTools.all(access(server))
        let output = try await tools[0].run(AssistantArguments(["from": "li", "text": "聚会"]))
        XCTAssertTrue(output.text.hasPrefix("2 message(s) in INBOX"), output.text)
        XCTAssertTrue(output.text.contains("uid 9 |"))
        XCTAssertLessThan(output.text.range(of: "uid 9")!.lowerBound, output.text.range(of: "uid 7")!.lowerBound)
        XCTAssertTrue(output.text.contains("周末聚会"))
        XCTAssertTrue(server.commands.contains { $0.hasPrefix("EXAMINE") })
        XCTAssertFalse(server.commands.contains { $0.hasPrefix("SELECT") || $0.contains("STORE") })
        XCTAssertTrue(server.commands.contains { $0.contains("CHARSET UTF-8") })
        XCTAssertTrue(server.sentLiteral, "non-ASCII search text goes as a literal")
        XCTAssertEqual(server.commands.last, "LOGOUT")
    }

    func testReadAndDraftReplyNeverSend() async throws {
        let server = FakeIMAPServer(messages: [7: Self.raw])
        let box = DraftBox()
        let tools = MailTools.all(access(server, composed: box))
        let read = try await tools[1].run(AssistantArguments(["uid": 7]))
        XCTAssertTrue(read.text.contains("Attachments: plan.pdf"))
        XCTAssertTrue(server.commands.contains { $0.contains("BODY.PEEK[]") })

        let reply = tools[2]
        XCTAssertEqual(reply.spec.effect, .outside)
        let preview = await reply.preview(AssistantArguments(["uid": 7, "body": "Sounds good!"]))
        XCTAssertEqual(preview?.fields.first?.value, "Li Wei <li@example.com>")
        XCTAssertEqual(preview?.fields.last?.value, "Re: 周末聚会")
        let output = try await reply.run(AssistantArguments(["uid": 7, "body": "Sounds good!"]))
        XCTAssertTrue(output.text.contains("has not been sent"))
        XCTAssertEqual(box.drafts, [MailDraft(to: ["Li Wei <li@example.com>"], subject: "Re: 周末聚会", body: "Sounds good!", inReplyTo: "<abc@example.com>")])
    }

    func testAWrongPasswordIsReported() async {
        let server = FakeIMAPServer(messages: [:], password: "other")
        do {
            _ = try await MailTools.all(access(server))[0].run(AssistantArguments([:]))
            XCTFail("login should fail")
        } catch {
            XCTAssertEqual(error as? IMAPError, .refused("[AUTHENTICATIONFAILED] Invalid credentials"))
        }
    }
}

final class DraftBox: @unchecked Sendable {
    var drafts: [MailDraft] = []
}

/// Just enough of an IMAP server for the client's commands.
final class FakeIMAPServer: IMAPConnection, @unchecked Sendable {
    private let messages: [Int: String]
    private let password: String
    private var outbox = Data("* OK ready\r\n".utf8)
    private var inbox = Data()
    private var awaitingLiteral: (tag: String, prefix: String, count: Int)?
    private(set) var commands: [String] = []
    private(set) var sentLiteral = false

    init(messages: [Int: String], password: String = "app-password") {
        self.messages = messages
        self.password = password
    }

    func send(_ data: Data) async throws {
        inbox.append(data)
        while true {
            if let pending = awaitingLiteral {
                guard inbox.count >= pending.count else { return }
                let literal = String(decoding: inbox.prefix(pending.count), as: UTF8.self)
                inbox.removeFirst(pending.count)
                awaitingLiteral = nil
                sentLiteral = true
                // The rest of the line follows the literal.
                guard let end = inbox.range(of: Data("\r\n".utf8)) else {
                    inbox = Data((pending.prefix + "\"" + literal + "\"").utf8) + inbox
                    return
                }
                let rest = String(decoding: inbox[inbox.startIndex..<end.lowerBound], as: UTF8.self)
                inbox.removeSubrange(inbox.startIndex..<end.upperBound)
                handle(pending.prefix + "\"" + literal + "\"" + rest)
                continue
            }
            guard let end = inbox.range(of: Data("\r\n".utf8)) else { return }
            let line = String(decoding: inbox[inbox.startIndex..<end.lowerBound], as: UTF8.self)
            inbox.removeSubrange(inbox.startIndex..<end.upperBound)
            if let match = line.range(of: "\\{(\\d+)\\}$", options: .regularExpression) {
                let count = Int(line[match].dropFirst().dropLast())!
                let tag = String(line.split(separator: " ")[0])
                awaitingLiteral = (tag, String(line[..<match.lowerBound]), count)
                outbox.append(Data("+ go ahead\r\n".utf8))
                continue
            }
            handle(line)
        }
    }

    private func handle(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 1)
        let tag = String(parts[0])
        let command = parts.count > 1 ? String(parts[1]) : ""
        commands.append(command)
        var reply = ""
        if command.hasPrefix("LOGIN") {
            guard command.hasSuffix("\"\(password)\"") else {
                outbox.append(Data("\(tag) NO [AUTHENTICATIONFAILED] Invalid credentials\r\n".utf8))
                return
            }
        } else if command.hasPrefix("EXAMINE") {
            reply = "* \(messages.count) EXISTS\r\n"
        } else if command.hasPrefix("UID SEARCH") {
            reply = "* SEARCH " + messages.keys.sorted().map(String.init).joined(separator: " ") + "\r\n"
        } else if command.hasPrefix("UID FETCH") {
            let set = command.split(separator: " ")[2]
            for uid in set.split(separator: ",").compactMap({ Int($0) }) {
                guard let raw = messages[uid] else { continue }
                let data = command.contains("HEADER.FIELDS") ? String(raw[..<raw.range(of: "Content-Type")!.lowerBound]) + "\r\n" : raw
                let bytes = Data(data.utf8)
                reply += "* \(uid) FETCH (UID \(uid) BODY[] {\(bytes.count)}\r\n"
                outbox.append(Data(reply.utf8))
                outbox.append(bytes)
                reply = ")\r\n"
            }
        } else if command.hasPrefix("LOGOUT") {
            reply = "* BYE\r\n"
        }
        outbox.append(Data((reply + "\(tag) OK done\r\n").utf8))
    }

    func receive() async throws -> Data {
        defer { outbox = Data() }
        return outbox
    }

    /// The next connection is greeted again.
    func close() { outbox = Data("* OK ready\r\n".utf8); inbox = Data() }
}

// MARK: - Calendar

final class FakeCalendar: CalendarStore, @unchecked Sendable {
    var allowed = true
    var items: [CalendarItem] = []
    var added: [CalendarItem] = []
    var asked: [Bool] = []

    func requestAccess(reminders: Bool) async -> Bool { asked.append(reminders); return allowed }
    func events(from: Date, to: Date) async throws -> [CalendarItem] {
        items.filter { ($0.start ?? .distantPast) >= from && ($0.start ?? .distantPast) < to }
    }
    func reminders(includeCompleted: Bool) async throws -> [CalendarItem] { items.filter { includeCompleted || !$0.completed } }
    func addEvent(_ item: CalendarItem) async throws { added.append(item) }
    func addReminder(_ item: CalendarItem) async throws { added.append(item) }
}

final class CalendarToolsTests: XCTestCase {
    private func day(_ text: String) -> Date { CalendarTools.date(text)!.date }

    func testEventsInARangeAndAQuery() async throws {
        let store = FakeCalendar()
        store.items = [
            CalendarItem(title: "Dentist", start: day("2026-12-05 15:00"), end: day("2026-12-05 16:00"), location: "Clinic", calendar: "Home"),
            CalendarItem(title: "Flight", start: day("2026-12-09 08:00"), calendar: "Travel"),
        ]
        let tools = CalendarTools.all(store)
        let all = try await tools[0].run(AssistantArguments(["start": "2026-12-05", "end": "2026-12-09"]))
        XCTAssertEqual(all.text.components(separatedBy: "\n").count, 2)
        XCTAssertTrue(all.text.contains("2026-12-05 15:00–16:00 | Dentist | Clinic | Home"), all.text)
        let one = try await tools[0].run(AssistantArguments(["start": "2026-12-01", "end": "2026-12-31", "query": "flight"]))
        XCTAssertFalse(one.text.contains("Dentist"))

        store.allowed = false
        let denied = try await tools[0].run(AssistantArguments(["start": "2026-12-05"]))
        XCTAssertTrue(denied.isError)
    }

    func testCreatingShowsTheExactItemFirst() async throws {
        let store = FakeCalendar()
        let create = CalendarTools.all(store)[2]
        XCTAssertEqual(create.spec.effect, .outside)
        let args = AssistantArguments(["title": "Dinner", "start": "2026-12-06 19:30", "duration_minutes": 90, "location": "Gion"])
        let preview = await create.preview(args)
        XCTAssertEqual(preview?.verb, "Add to Calendar")
        XCTAssertEqual(preview?.fields.map(\.value), ["Dinner", "Sun 2026-12-06 19:30–21:00", "Gion"])
        XCTAssertTrue(store.added.isEmpty, "a preview adds nothing")
        _ = try await create.run(args)
        XCTAssertEqual(store.added.first?.end, day("2026-12-06 21:00"))

        let reminder = CalendarTools.all(store)[3]
        let allDay = await reminder.preview(AssistantArguments(["title": "Pack", "due": "2026-12-08"]))
        XCTAssertEqual(allDay?.fields.last?.value, "Tue 2026-12-08")
        let none = await reminder.preview(AssistantArguments([:]))
        XCTAssertNil(none)
    }
}

// MARK: - Photos

final class FakePhotos: PhotoLibrary, @unchecked Sendable {
    var allowed = true
    var photos: [PhotoInfo] = []
    var images: [String: Data] = [:]
    func requestAccess() async -> Bool { allowed }
    func photos(from: Date, to: Date, limit: Int, screenshotsOnly: Bool) async throws -> [PhotoInfo] {
        Array(photos.filter { !screenshotsOnly || $0.isScreenshot }.prefix(limit))
    }
    func jpeg(_ id: String, maxPixels: Int) async throws -> Data? { images[id].flatMap { PhotoTools.downscale($0, maxPixels: maxPixels) } }
}

final class PhotoToolsTests: XCTestCase {
    /// A white 1600×800 image with black text, as PNG.
    private func rendered(_ text: String) -> Data {
        let width = 1600, height = 800
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 140, nil)
        let attributed = CFAttributedStringCreate(nil, text as CFString, [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)] as CFDictionary)!
        context.textPosition = CGPoint(x: 100, y: 330)
        CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }

    func testDownscaleCapsTheLongSide() throws {
        let small = try XCTUnwrap(PhotoTools.downscale(rendered("X")))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(small as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1024)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 512)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary], "no location leaves with the image")
    }

    func testAnalyzeReadsTextOnTheDeviceAndAttachesImages() async throws {
        let library = FakePhotos()
        library.photos = [PhotoInfo(id: "a", date: CalendarTools.date("2026-12-03 10:00")!.date, latitude: 35.0116, longitude: 135.7681, isScreenshot: true)]
        library.images = ["a": rendered("TICKET 42")]
        let tools = PhotoTools.all(library)
        let found = try await tools[0].run(AssistantArguments(["start": "2026-12-03", "screenshots_only": true]))
        XCTAssertTrue(found.text.contains("id a | 2026-12-03 10:00 | near 35.012,135.768 | screenshot"), found.text)

        let analyzed = try await tools[1].run(AssistantArguments(["ids": ["a", "missing"], "tool_title": "Look"]))
        XCTAssertTrue(analyzed.text.contains("TICKET 42"), analyzed.text)
        XCTAssertTrue(analyzed.text.contains("id missing: not available"))
        XCTAssertEqual(analyzed.images.count, 1)

        let textOnly = try await tools[1].run(AssistantArguments(["ids": "a", "include_images": false]))
        XCTAssertTrue(textOnly.images.isEmpty)

        library.allowed = false
        let denied = try await tools[0].run(AssistantArguments(["start": "2026-12-03"]))
        XCTAssertTrue(denied.isError)
    }
}
