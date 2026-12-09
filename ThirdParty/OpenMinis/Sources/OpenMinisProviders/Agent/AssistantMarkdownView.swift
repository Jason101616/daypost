// Written for Daypost, after OpenMinis's chat Markdown
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0): the same cmark-gfm parse
// (`MinisMarkdownParser.swift`, ported unchanged) drawn in SwiftUI instead of
// upstream's UIKit TextKit stack (`Views/Chat/Markdown`), so it runs on iOS
// and macOS. Blocks as upstream renders them: headings, paragraphs, bulleted,
// numbered and task lists, quotes, fenced code with its language and a Copy
// button, GFM tables, rules, and math typeset with SwiftMath as upstream
// (`AssistantMathRenderer`, after `SwiftMathRenderer` / `MathAttachment`):
// inline formulas sit on the text baseline, display formulas are centred and
// scroll sideways when wider than the line (upstream wraps them at relations).
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public struct AssistantMarkdownView: View {
    let blocks: [BlockNode]

    public init(_ markdown: String) {
        blocks = MarkdownContent(markdown).blocks
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Inline content as one `Text`, with inline math typeset in place.
    @MainActor
    static func text(_ inlines: [InlineNode], base: AttributeContainer = AttributeContainer(), scale: CGFloat) -> Text {
        guard inlines.contains(where: \.containsMath) else { return Text(attributed(inlines, base: base)) }
        var result = Text(verbatim: "")
        var run: [InlineNode] = []
        func flush() {
            if !run.isEmpty { result = result + Text(attributed(run, base: base)); run = [] }
        }
        for node in inlines {
            guard node.containsMath else { run.append(node); continue }
            flush()
            var inner = base
            switch node {
            case let .inlineMath(latex):
                result = result + mathText(latex, scale: scale)
                continue
            case .emphasis:
                inner.inlinePresentationIntent = (inner.inlinePresentationIntent ?? []).union(.emphasized)
            case .strong:
                inner.inlinePresentationIntent = (inner.inlinePresentationIntent ?? []).union(.stronglyEmphasized)
            case .strikethrough:
                inner.strikethroughStyle = .single
            case let .link(destination, _):
                if let url = URL(string: destination), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    inner.link = url
                }
            default:
                break
            }
            result = result + text(node.children, base: inner, scale: scale)
        }
        flush()
        return result
    }

    @MainActor
    static func mathText(_ latex: String, scale: CGFloat) -> Text {
        guard let math = AssistantMathRenderer.render(latex: latex, displayMode: false,
                                                      fontSize: AssistantMathRenderer.bodyFontSize, scale: scale) else {
            return Text(AssistantMathRenderer.fallback(latex: latex))
        }
        return Text(Image(math.image, scale: scale, label: Text(verbatim: latex)).renderingMode(.template))
            .baselineOffset(-math.baselineFromBottom)
    }

    /// The text a block tree reads as, for tests and accessibility.
    static func attributed(_ inlines: [InlineNode], base: AttributeContainer = AttributeContainer()) -> AttributedString {
        var out = AttributedString()
        for node in inlines {
            switch node {
            case let .text(text):
                out += AttributedString(text, attributes: base)
            case .softBreak:
                out += AttributedString(" ", attributes: base)
            case .lineBreak:
                out += AttributedString("\n", attributes: base)
            case let .code(code), let .inlineMath(code):
                var attributes = base
                attributes.font = .system(.body, design: .monospaced)
                attributes.backgroundColor = Color.secondary.opacity(0.15)
                out += AttributedString(code, attributes: attributes)
            case let .html(html):
                out += AttributedString(html, attributes: base)
            case let .emphasis(children):
                var part = attributed(children, base: base)
                part.inlinePresentationIntent = (part.inlinePresentationIntent ?? []).union(.emphasized)
                out += part
            case let .strong(children):
                var part = attributed(children, base: base)
                part.inlinePresentationIntent = (part.inlinePresentationIntent ?? []).union(.stronglyEmphasized)
                out += part
            case let .strikethrough(children):
                var part = attributed(children, base: base)
                part.strikethroughStyle = .single
                out += part
            case let .link(destination, children):
                var part = attributed(children, base: base)
                if let url = URL(string: destination), ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                    part.link = url
                }
                out += part
            case let .image(source, children):
                // Remote images are not fetched in a chat about private data:
                // shown as a link the user can choose to open.
                var part = AttributedString("[" + String(attributed(children).characters) + "]", attributes: base)
                if let url = URL(string: source), url.scheme?.lowercased() == "https" { part.link = url }
                out += part
            }
        }
        return out
    }
}

extension InlineNode {
    var containsMath: Bool {
        if case .inlineMath = self { return true }
        return children.contains { $0.containsMath }
    }
}

private struct MarkdownBlockView: View {
    let block: BlockNode
    @Environment(\.displayScale) private var scale

    var body: some View {
        switch block {
        case let .paragraph(content):
            AssistantMarkdownView.text(content, scale: scale)
                .fixedSize(horizontal: false, vertical: true)
        case let .heading(level, content):
            AssistantMarkdownView.text(content, scale: scale)
                .font(level <= 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case let .blockquote(children):
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5).fill(Color.secondary.opacity(0.4)).frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in MarkdownBlockView(block: child) }
                }
                .foregroundStyle(.secondary)
            }
        case let .bulletedList(_, items):
            list(items.map { ("•", $0.children) })
        case let .numberedList(_, start, items):
            list(items.enumerated().map { ("\(start + $0.offset).", $0.element.children) })
        case let .taskList(_, items):
            list(items.map { ($0.isCompleted ? "☑︎" : "☐", $0.children) })
        case let .codeBlock(fenceInfo, content):
            MarkdownCodeBlock(language: fenceInfo, code: content)
        case let .htmlBlock(content):
            Text(content).font(.callout.monospaced()).foregroundStyle(.secondary)
        case let .table(_, rows):
            MarkdownTable(rows: rows)
        case .thematicBreak:
            Divider()
        case let .mathBlock(content):
            MarkdownMathBlock(latex: content)
        }
    }

    private func list(_ items: [(String, [BlockNode])]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(item.0).monospacedDigit().foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(item.1.enumerated()), id: \.offset) { _, child in MarkdownBlockView(block: child) }
                    }
                }
            }
        }
    }
}

private struct MarkdownCodeBlock: View {
    let language: String?
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language.flatMap { $0.isEmpty ? nil : $0 } ?? "code")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    Self.copy(code)
                    copied = true
                }
                .font(.caption)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("assistant-code-copy")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code.hasSuffix("\n") ? String(code.dropLast()) : code)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(.horizontal, 10).padding(.bottom, 10)
            }
        }
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("assistant-code-block")
    }

    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #elseif canImport(AppKit)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}

private struct MarkdownMathBlock: View {
    let latex: String
    @Environment(\.displayScale) private var scale

    var body: some View {
        Group {
            if let math = AssistantMathRenderer.render(latex: latex, displayMode: true,
                                                       fontSize: AssistantMathRenderer.bodyFontSize, scale: scale) {
                let image = Image(math.image, scale: scale, label: Text(verbatim: latex))
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
                ViewThatFits(in: .horizontal) {
                    image
                    ScrollView(.horizontal, showsIndicators: false) { image }
                }
            } else {
                Text(AssistantMathRenderer.fallback(latex: latex))
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 4)
        .contextMenu {
            Button("Copy LaTeX") { MarkdownCodeBlock.copy(latex) }
        }
        .accessibilityIdentifier("assistant-math-block")
    }
}

private struct MarkdownTable: View {
    let rows: [RawTableRow]
    @Environment(\.displayScale) private var scale

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    GridRow {
                        ForEach(Array(row.cells.enumerated()), id: \.offset) { _, cell in
                            AssistantMarkdownView.text(cell.content, scale: scale)
                                .fontWeight(index == 0 ? .semibold : .regular)
                        }
                    }
                    if index == 0 { Divider() }
                }
            }
            .padding(10)
        }
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }
}
