// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Based on upstream `Agent/Markdown/SwiftMathRenderer.swift`: typeset LaTeX
// with SwiftMath (MIT), decline text SwiftMath 1.7.3 draws blank (CJK and
// other scalars above U+2FFF), upstream's LaTeX preprocessing, its baseline
// arithmetic, and its Unicode fallback (`latexToUnicode`, `markScripts`,
// super/subscript maps). Adapted for Daypost: one path for iOS and macOS that
// draws SwiftMath's display list into a CGImage meant as a template image, so
// SwiftUI tints it with the text colour (upstream resolved a colour per
// appearance); the fallback is an AttributedString instead of a bitmap.
// Nothing leaves the device.
import CoreGraphics
import Foundation
import SwiftMath
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A typeset formula: a black-on-clear image to draw as a template.
public final class AssistantMathImage: NSObject {
    public let image: CGImage
    /// Size in points.
    public let size: CGSize
    /// Distance from the image's bottom edge up to the formula's baseline, in points.
    public let baselineFromBottom: CGFloat

    init(image: CGImage, size: CGSize, baselineFromBottom: CGFloat) {
        self.image = image
        self.size = size
        self.baselineFromBottom = baselineFromBottom
    }
}

@MainActor
public enum AssistantMathRenderer {
    private static let cache: NSCache<NSString, AssistantMathImage> = {
        let cache = NSCache<NSString, AssistantMathImage>()
        cache.countLimit = 256
        return cache
    }()

    /// The body text size the formulas are set at.
    public static var bodyFontSize: CGFloat {
        #if canImport(UIKit)
        UIFont.preferredFont(forTextStyle: .body).pointSize
        #else
        NSFont.preferredFont(forTextStyle: .body).pointSize
        #endif
    }

    /// Typesets `latex`, or nil when SwiftMath cannot (a parse error, or text
    /// it would draw blank) and the caller should show `fallback(latex:)`.
    public static func render(latex: String, displayMode: Bool, fontSize: CGFloat, scale: CGFloat) -> AssistantMathImage? {
        let key = "\(displayMode ? "D" : "I"):\(Int(fontSize * 10)):\(Int(scale)):\(latex)" as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let preprocessed = preprocessLatex(latex)
        guard !preprocessed.isEmpty, !containsUnrenderableText(preprocessed) else { return nil }

        let label = MTMathUILabel()
        label.displayErrorInline = false
        label.latex = preprocessed
        label.fontSize = fontSize
        label.textColor = MTColor.black
        label.labelMode = displayMode ? .display : .text
        label.textAlignment = .left
        guard label.error == nil else { return nil }

        // Size the label first so its own layout places the display list for
        // this frame (upstream issue #117-4), then read where the baseline went.
        let probe = label.intrinsicContentSizeForLayout
        guard probe.width > 0, probe.height > 0 else { return nil }
        let horizontalPadding: CGFloat = 4
        let size = CGSize(width: ceil(probe.width + horizontalPadding), height: ceil(max(probe.height, fontSize / 2)))
        label.frame = CGRect(origin: .zero, size: size)
        label.runLayout()
        guard let display = label.displayList else { return nil }

        var height = display.ascent + display.descent
        if height < fontSize / 2 { height = fontSize / 2 }
        let baselineFromBottom = (size.height - height) / 2 + display.descent

        let pixelWidth = Int(ceil(size.width * scale)), pixelHeight = Int(ceil(size.height * scale))
        guard pixelWidth > 0, pixelHeight > 0,
              let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // A bitmap context is already bottom-up, the coordinate system
        // SwiftMath lays its display list out in.
        context.scaleBy(x: scale, y: scale)
        display.draw(context)
        guard let image = context.makeImage() else { return nil }

        let result = AssistantMathImage(image: image, size: size, baselineFromBottom: baselineFromBottom)
        cache.setObject(result, forKey: key)
        return result
    }

    // MARK: - Upstream's preprocessing

    /// SwiftMath 1.7.3 skips characters it has no atom for (CJK among them),
    /// so `\text{中文}` parses and draws nothing. Upstream issue #117-2.
    static func containsUnrenderableText(_ latex: String) -> Bool {
        latex.unicodeScalars.contains { $0.value > 0x2FFF }
    }

    static func preprocessLatex(_ latex: String) -> String {
        var s = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        let replacements: [(String, String)] = [
            ("\\dots", "\\ldots"), ("\\implies", "\\Rightarrow"), ("\\iff", "\\Leftrightarrow"),
            ("\\dfrac", "\\frac"), ("\\tfrac", "\\frac"),
            ("\\begin{align}", "\\begin{aligned}"), ("\\end{align}", "\\end{aligned}"),
            ("\\begin{align*}", "\\begin{aligned}"), ("\\end{align*}", "\\end{aligned}"),
            ("\\begin{gather}", "\\begin{gathered}"), ("\\end{gather}", "\\end{gathered}"),
            ("\\begin{gather*}", "\\begin{gathered}"), ("\\end{gather*}", "\\end{gathered}"),
            ("\\bold{", "\\mathbf{"), ("\\displaystyle", ""),
        ]
        for (from, to) in replacements { s = s.replacingOccurrences(of: from, with: to) }
        return s
    }

    // MARK: - Unicode fallback (upstream's renderFallback, as text)

    /// The formula as readable text — Greek letters, operators, and
    /// super/subscripts — for when it cannot be typeset.
    public static func fallback(latex: String) -> AttributedString {
        let unicode = latexToUnicode(latex)
        var out = AttributedString()
        var depth = 0
        var superscript = true
        for ch in unicode {
            if ch == supOpen { depth += 1; superscript = true; continue }
            if ch == subOpen { depth += 1; superscript = false; continue }
            if ch == scriptClose { depth = max(0, depth - 1); continue }
            guard depth > 0 else { out += AttributedString(String(ch)); continue }
            if depth == 1, let mapped = (superscript ? superscriptMap : subscriptMap)[ch] {
                out += AttributedString(String(mapped))
                continue
            }
            var part = AttributedString(String(ch))
            part.baselineOffset = (superscript ? 1 : -1) * 0.34 * bodyFontSize * (depth == 1 ? 1 : 1.35)
            part.font = .caption
            out += part
        }
        return out
    }

    static func latexToUnicode(_ latex: String) -> String {
        var s = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        func replace(_ pattern: String, _ template: String) {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return }
            s = regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
        }
        replace(#"\\(?:text|textbf|mathrm|operatorname|mathbf|bold)\{([^}]*)\}"#, "$1")
        replace(#"\\(?:frac|dfrac|tfrac)\{([^}]*)\}\{([^}]*)\}"#, "$1/$2")
        replace(#"\\sqrt\{([^}]*)\}"#, "√($1)")
        for (command, symbol) in symbolReplacements {
            s = s.replacingOccurrences(of: command, with: symbol)
        }
        replace(#"\\[a-zA-Z]+"#, "")
        s = markScripts(in: s)
        s = s.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        replace(#" {3,}"#, "  ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Longer commands first where one is a prefix of another, as upstream's order.
    private static let symbolReplacements: [(String, String)] = [
        ("\\div", "÷"), ("\\times", "×"), ("\\cdot", "·"),
        ("\\pm", "±"), ("\\mp", "∓"), ("\\leq", "≤"), ("\\geq", "≥"),
        ("\\neq", "≠"), ("\\approx", "≈"), ("\\equiv", "≡"),
        ("\\infty", "∞"), ("\\sum", "∑"), ("\\prod", "∏"),
        ("\\int", "∫"), ("\\partial", "∂"), ("\\nabla", "∇"),
        ("\\forall", "∀"), ("\\exists", "∃"),
        ("\\in", "∈"), ("\\notin", "∉"), ("\\subset", "⊂"), ("\\supset", "⊃"),
        ("\\cup", "∪"), ("\\cap", "∩"),
        ("\\to", "→"), ("\\rightarrow", "→"), ("\\leftarrow", "←"),
        ("\\Rightarrow", "⇒"), ("\\Leftarrow", "⇐"), ("\\Leftrightarrow", "⇔"),
        ("\\implies", "⇒"), ("\\iff", "⇔"),
        ("\\ldots", "…"), ("\\cdots", "⋯"), ("\\vdots", "⋮"),
        ("\\circ", "°"), ("\\degree", "°"), ("\\deg", "°"),
        ("\\prime", "′"), ("\\angle", "∠"), ("\\perp", "⊥"), ("\\propto", "∝"),
        ("\\alpha", "α"), ("\\beta", "β"), ("\\gamma", "γ"), ("\\delta", "δ"),
        ("\\epsilon", "ε"), ("\\zeta", "ζ"), ("\\eta", "η"), ("\\theta", "θ"),
        ("\\iota", "ι"), ("\\kappa", "κ"), ("\\lambda", "λ"), ("\\mu", "μ"),
        ("\\nu", "ν"), ("\\xi", "ξ"), ("\\pi", "π"), ("\\rho", "ρ"),
        ("\\sigma", "σ"), ("\\tau", "τ"), ("\\upsilon", "υ"), ("\\phi", "φ"),
        ("\\chi", "χ"), ("\\psi", "ψ"), ("\\omega", "ω"),
        ("\\Gamma", "Γ"), ("\\Delta", "Δ"), ("\\Theta", "Θ"), ("\\Lambda", "Λ"),
        ("\\Xi", "Ξ"), ("\\Pi", "Π"), ("\\Sigma", "Σ"), ("\\Phi", "Φ"),
        ("\\Psi", "Ψ"), ("\\Omega", "Ω"),
        ("\\quad", "  "), ("\\qquad", "    "), ("\\,", " "),
        ("\\;", " "), ("\\!", ""),
        ("\\displaystyle", ""), ("\\left", ""), ("\\right", ""),
        ("\\big", ""), ("\\Big", ""), ("\\bigg", ""), ("\\Bigg", ""),
    ]

    private static let supOpen: Character = "\u{E000}"
    private static let subOpen: Character = "\u{E001}"
    private static let scriptClose: Character = "\u{E002}"

    /// Wraps each `^x`, `^{…}`, `_x`, `_{…}` in private-use markers.
    static func markScripts(in input: String) -> String {
        var out = ""
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i]
            guard ch == "^" || ch == "_" else {
                out.append(ch)
                i = input.index(after: i)
                continue
            }
            let opener = ch == "^" ? supOpen : subOpen
            var j = input.index(after: i)
            guard j < input.endIndex else { break }
            if input[j] == "{" {
                var depth = 0
                var body = ""
                var closed = false
                while j < input.endIndex {
                    let c = input[j]
                    if c == "{" {
                        depth += 1
                        if depth == 1 { j = input.index(after: j); continue }
                    } else if c == "}" {
                        depth -= 1
                        if depth == 0 { closed = true; j = input.index(after: j); break }
                    }
                    body.append(c)
                    j = input.index(after: j)
                }
                if closed {
                    let inner = markScripts(in: body)
                    if !inner.isEmpty { out.append(opener); out.append(contentsOf: inner); out.append(scriptClose) }
                } else if !body.isEmpty {
                    out.append(contentsOf: markScripts(in: body))
                }
                i = j
                continue
            }
            let c = input[j]
            if c != " " { out.append(opener); out.append(c); out.append(scriptClose) }
            i = input.index(after: j)
        }
        return out
    }

    private static let superscriptMap: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "−": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "n": "ⁿ", "i": "ⁱ",
    ]

    private static let subscriptMap: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "−": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ",
        "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ",
        "s": "ₛ", "t": "ₜ", "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
    ]
}

private extension MTMathUILabel {
    var intrinsicContentSizeForLayout: CGSize {
        #if canImport(UIKit)
        intrinsicContentSize
        #else
        fittingSize
        #endif
    }

    /// Runs SwiftMath's layout now: an off-screen label never gets a pass.
    func runLayout() {
        #if canImport(UIKit)
        layoutSubviews()
        #else
        layout()
        #endif
    }
}
