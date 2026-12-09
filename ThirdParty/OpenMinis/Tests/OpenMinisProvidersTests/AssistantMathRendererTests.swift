import SwiftUI
import XCTest
@testable import OpenMinisProviders

@MainActor
final class AssistantMathRendererTests: XCTestCase {
    func testTypesetsInlineAndDisplayMath() throws {
        let inline = try XCTUnwrap(AssistantMathRenderer.render(latex: "x^2 + y^2", displayMode: false, fontSize: 17, scale: 2))
        XCTAssertGreaterThan(inline.size.width, 20)
        XCTAssertGreaterThan(inline.size.height, 8)
        XCTAssertEqual(inline.image.width, Int(ceil(inline.size.width * 2)))
        // The baseline sits inside the image, above its bottom edge.
        XCTAssertGreaterThanOrEqual(inline.baselineFromBottom, 0)
        XCTAssertLessThan(inline.baselineFromBottom, inline.size.height)

        let display = try XCTUnwrap(AssistantMathRenderer.render(latex: "\\frac{a}{b} = \\sum_{i=1}^{n} i", displayMode: true, fontSize: 17, scale: 2))
        XCTAssertGreaterThan(display.size.height, inline.size.height)
        XCTAssertTrue(hasInk(display.image), "the formula must actually draw")
    }

    func testDeclinesWhatSwiftMathCannotDraw() {
        XCTAssertNil(AssistantMathRenderer.render(latex: "\\frac{a}{", displayMode: false, fontSize: 17, scale: 2))
        // SwiftMath 1.7.3 draws CJK blank (upstream issue #117-2).
        XCTAssertNil(AssistantMathRenderer.render(latex: "\\text{速度} = v", displayMode: false, fontSize: 17, scale: 2))
        XCTAssertNil(AssistantMathRenderer.render(latex: "   ", displayMode: true, fontSize: 17, scale: 2))
    }

    func testUpstreamPreprocessing() {
        XCTAssertEqual(AssistantMathRenderer.preprocessLatex(" \\dfrac{1}{2} \\implies x "), "\\frac{1}{2} \\Rightarrow x")
        XCTAssertEqual(AssistantMathRenderer.preprocessLatex("\\begin{align*}a\\end{align*}"), "\\begin{aligned}a\\end{aligned}")
        XCTAssertNotNil(AssistantMathRenderer.render(latex: "\\begin{align}a &= b\\end{align}", displayMode: true, fontSize: 17, scale: 1))
    }

    func testUnicodeFallback() {
        XCTAssertEqual(AssistantMathRenderer.latexToUnicode("\\alpha \\leq \\frac{1}{2}"), "α ≤ 1/2")
        XCTAssertEqual(String(AssistantMathRenderer.fallback(latex: "x^2 + a_1").characters), "x² + a₁")
        XCTAssertEqual(String(AssistantMathRenderer.fallback(latex: "\\text{速度} = v_t").characters), "速度 = vₜ")
        // A script with no Unicode form stays in line, raised.
        let raised = AssistantMathRenderer.fallback(latex: "e^{x}")
        XCTAssertEqual(String(raised.characters), "ex")
        XCTAssertNotNil(raised.runs.last?.baselineOffset)
    }

    func testInlineMathIsFoundInsideStyledText() {
        let blocks = MarkdownContent("Energy **is $E = mc^2$** here").blocks
        guard case let .paragraph(content)? = blocks.first else { return XCTFail("expected a paragraph") }
        XCTAssertTrue(content.contains { $0.containsMath })
        XCTAssertFalse(InlineNode.text("plain $5").containsMath)
        _ = AssistantMarkdownView.text(content, scale: 2)
    }

    func testDisplayMathBlockIsParsed() {
        let blocks = MarkdownContent("Before\n\n$$\n\\int_0^1 x\\,dx\n$$\n\nAfter").blocks
        XCTAssertTrue(blocks.contains { if case .mathBlock = $0 { return true } else { return false } })
    }

    private func hasInk(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return false }
        let length = CFDataGetLength(data)
        let alphaOffset = 3 // premultipliedLast RGBA
        return stride(from: alphaOffset, to: length, by: 4).contains { bytes[$0] > 0 }
    }
}
