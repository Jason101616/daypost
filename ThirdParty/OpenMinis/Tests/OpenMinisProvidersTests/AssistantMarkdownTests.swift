import SwiftUI
import XCTest
@testable import OpenMinisProviders

/// Chat Markdown: upstream's cmark-gfm parse, and what the SwiftUI renderer
/// makes of inline text.
final class AssistantMarkdownTests: XCTestCase {
    func testBlocksAsUpstreamParsesThem() {
        let blocks = MarkdownContent("""
        # Lisbon
        Three **sunny** days.

        - Alfama
        - [x] Tram 28

        ```swift
        let day = 1
        ```

        | Day | Place |
        | --- | --- |
        | 1 | Belém |
        """).blocks
        // A list with any checkbox is one task list (upstream's GFM parse).
        guard blocks.count == 5 else { return XCTFail("\(blocks)") }
        XCTAssertEqual(blocks[0], .heading(level: 1, content: [.text("Lisbon")]))
        XCTAssertEqual(blocks[1], .paragraph(content: [.text("Three "), .strong(children: [.text("sunny")]), .text(" days.")]))
        guard case let .taskList(_, items) = blocks[2] else { return XCTFail("\(blocks[2])") }
        XCTAssertEqual(items.map(\.isCompleted), [false, true])
        XCTAssertEqual(blocks[3], .codeBlock(fenceInfo: "swift", content: "let day = 1\n"))
        guard case let .table(_, rows) = blocks[4] else { return XCTFail("\(blocks[4])") }
        XCTAssertEqual(rows.count, 2)
    }

    func testInlineStylesCodeAndOnlySafeLinks() {
        guard case let .paragraph(inlines) = MarkdownContent("Run `ls`, see [docs](https://example.com) or [x](javascript:alert(1)) ![p](https://example.com/a.png)").blocks.first else {
            return XCTFail()
        }
        let text = AssistantMarkdownView.attributed(inlines)
        XCTAssertEqual(String(text.characters), "Run ls, see docs or x [p]")
        let links = text.runs.compactMap(\.link)
        XCTAssertEqual(links, [URL(string: "https://example.com")!, URL(string: "https://example.com/a.png")!], "javascript: is not a link")
        XCTAssertTrue(text.runs.contains { $0.font != nil }, "inline code is monospaced")
    }

    func testAnUnfinishedStreamStillRenders() {
        // Mid-stream: an open fence and a half-written table.
        let blocks = MarkdownContent("Here:\n```py\nprint(1)").blocks
        XCTAssertEqual(blocks.last, .codeBlock(fenceInfo: "py", content: "print(1)\n"))
    }
}
