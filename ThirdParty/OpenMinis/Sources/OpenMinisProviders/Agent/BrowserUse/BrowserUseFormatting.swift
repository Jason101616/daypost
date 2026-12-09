// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/BrowserUse/BrowserUseManager.swift`: how page-script results are
// turned into text for the model (click, type, scroll, hover, get_text,
// find_elements, get_backbone, scroll_and_collect), and execute_js's in-page
// normalizer and JSON stringifier with their depth caps, unchanged.
import Foundation

enum BrowserUseFormat {
    static func formatScrollAndCollectResult(_ json: [String: Any]) -> String {
        let collected = json["itemsCollected"] as? Int ?? 0
        let totalSeen = json["totalItemsSeen"] as? Int ?? 0
        let steps = json["scrollSteps"] as? Int ?? 0
        let scrollPos = json["scrollPosition"] as? Int ?? 0
        let selector = json["itemSelector"] as? String ?? "?"

        var lines: [String] = []
        lines.append("Collected \(collected) unique items (\(totalSeen) total seen) over \(steps) scroll steps")
        lines.append("  Item selector: \(selector)")
        lines.append("  Final scroll position: \(scrollPos)")
        lines.append("")

        if let items = json["items"] as? [String] {
            for (i, item) in items.enumerated() {
                // Compact: replace excessive newlines
                let compact = item.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
                lines.append("[\(i + 1)] \(compact)")
            }
        }

        return lines.joined(separator: "\n")
    }

    /// Format backbone result as a compact readable tree.
    static func formatBackboneResult(_ json: [String: Any]) -> String {
        let nodeCount = json["nodeCount"] as? Int ?? 0
        let depth = json["depth"] as? Int ?? 0
        let merged = json["merged"] as? Int ?? 0
        var lines: [String] = []
        lines.append("Page backbone: \(nodeCount) nodes, depth \(depth), \(merged) merged")

        if let backbone = json["backbone"] as? [[String: Any]] {
            for node in backbone {
                formatBackboneNode(node, indent: 0, lines: &lines)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// [T-ios-browseruse-sanitize-recursion] Same unbounded-recursion exposure
    /// as `sanitizeForJSON`, found while auditing this file: the tree walked
    /// here is parsed straight out of `getBackbone`'s JS return value. The JS
    /// takes a `maxDepth`, but that cap is enforced *by the page's own
    /// JavaScript* — a page that returns a deeper tree than it was asked for
    /// is exactly the input we cannot trust. Cap the native walk too.
    static func formatBackboneNode(_ node: [String: Any], indent: Int, lines: inout [String]) {
        if indent > maxSanitizeDepth {
            lines.append("\(String(repeating: "  ", count: indent))\(sanitizeTruncationMarker)")
            return
        }
        let pad = String(repeating: "  ", count: indent)
        let tag = node["tag"] as? String ?? "?"
        let sel = node["sel"] as? String ?? ""
        let rect = node["rect"] as? String ?? ""

        // Compact single-line: <TAG> #id .cls [role] | sel | rect
        var header = "\(pad)<\(tag)>"
        if let id = node["id"] as? String, !id.isEmpty { header += " #\(id)" }
        if let cls = node["cls"] as? String, !cls.isEmpty { header += " .\(cls.replacingOccurrences(of: " ", with: "."))" }
        if let role = node["role"] as? String { header += " [\(role)]" }
        header += " | \(sel) | \(rect)"
        lines.append(header)

        // Content details on indented lines, only if present
        if let text = node["text"] as? String, !text.isEmpty {
            lines.append("\(pad)  \"\(text)\"")
        }
        if let href = node["href"] as? String, !href.isEmpty {
            lines.append("\(pad)  → \(href)")
        }
        if let img = node["img"] as? String, !img.isEmpty {
            lines.append("\(pad)  img: \(img)")
        }
        if let input = node["input"] as? String, !input.isEmpty {
            lines.append("\(pad)  input: \(input)")
        }

        if let children = node["children"] as? [[String: Any]] {
            for child in children {
                formatBackboneNode(child, indent: indent + 1, lines: &lines)
            }
        }
    }

    static func wrapExecuteJSReturn(_ script: String) -> String {
        // The user script keeps top-level `return`/`await` by staying the body
        // of its own async function, which we then await.
        """
        const __minisNormalize = (function () {
            const MAX_DEPTH = 32;
            function norm(v, depth, seen) {
                if (v === null || v === undefined) return null;
                const t = typeof v;
                if (t === 'number') return isFinite(v) ? v : String(v);
                if (t === 'string' || t === 'boolean') return v;
                if (t === 'bigint') return String(v);
                if (t === 'function' || t === 'symbol') return undefined;
                if (depth >= MAX_DEPTH) return '[max depth]';
                if (seen.has(v)) return '[circular]';
                seen.add(v);
                try {
                    if (Array.isArray(v)) {
                        const out = [];
                        for (let i = 0; i < v.length; i++) out.push(norm(v[i], depth + 1, seen));
                        return out;
                    }
                    // DOMRect/DOMPoint/DOMMatrix and friends all implement
                    // toJSON(); so do Date and URL, whose JSON form is the
                    // useful one anyway.
                    if (typeof v.toJSON === 'function') {
                        return norm(v.toJSON(), depth + 1, seen);
                    }
                    if (v instanceof Error) {
                        return { name: v.name, message: v.message, stack: String(v.stack || '') };
                    }
                    if (typeof Node !== 'undefined' && v instanceof Node) {
                        return { nodeName: v.nodeName, id: v.id || null,
                                 text: String(v.textContent || '').substring(0, 200) };
                    }
                    if (typeof v[Symbol.iterator] === 'function' && !(v instanceof String)) {
                        const out = [];
                        for (const item of v) {
                            out.push(norm(item, depth + 1, seen));
                            if (out.length >= 1000) break;
                        }
                        return out;
                    }
                    // Plain object, or a host object whose own enumerable
                    // properties are the best available description.
                    const out = {};
                    for (const k in v) {
                        const got = norm(v[k], depth + 1, seen);
                        if (got !== undefined) out[k] = got;
                    }
                    return out;
                } finally {
                    seen.delete(v);
                }
            }
            return function (v) {
                try { return norm(v, 0, new WeakSet()); } catch (e) { return v; }
            };
        })();
        const __minisResult = await (async () => {
        \(script)
        })();
        return __minisNormalize(__minisResult);
        """
    }

    static func stringifyJSReturn(_ value: Any?) -> String {
        guard let value else { return "null" }
        if let str = value as? String { return str }
        // `isValidJSONObject` accepts dictionaries/arrays containing NaN or
        // ±Infinity, but `JSONSerialization.data(...)` then raises an
        // NSInvalidArgumentException at write time. That's an Objective-C
        // exception, not a Swift error, so `try?` cannot catch it and the
        // app aborts. Replace any non-finite numbers with NSNull before
        // serialising.
        let sanitized = sanitizeForJSON(value)
        if JSONSerialization.isValidJSONObject(sanitized) {
            if let data = try? JSONSerialization.data(withJSONObject: sanitized, options: []),
               let s = String(data: data, encoding: .utf8) {
                return s
            }
        }
        // `isValidJSONObject` requires the top level to be an array or
        // dictionary, so naked scalars (NSNumber, NSNull, Bool) fall here.
        // Use `.fragmentsAllowed` which accepts any JSON value at the root.
        if let data = try? JSONSerialization.data(
            withJSONObject: sanitized, options: [.fragmentsAllowed]
        ), let s = String(data: data, encoding: .utf8) {
            return s
        }
        return String(describing: value)
    }

    /// [T-ios-browseruse-sanitize-recursion] Maximum nesting depth walked by
    /// `sanitizeForJSON`. The input is a web page's JS return value, i.e.
    /// attacker-influenceable, and the recursion overflowed the stack in the
    /// field (crash DPiWjaIX, ~2900 frames). Real return values nest a handful
    /// of levels; 64 matches the cap `OpenAIProvider.estimateSerializedSize`
    /// uses for the same class of untrusted-nesting problem.
    static let maxSanitizeDepth = 64

    /// Placeholder substituted for a subtree deeper than `maxSanitizeDepth`.
    /// This value is read by an LLM as a tool result, so it says what happened
    /// rather than silently becoming null.
    static let sanitizeTruncationMarker = "[truncated: nesting deeper than \(maxSanitizeDepth) levels]"

    /// Recursively replace non-finite Doubles/Floats (NaN, ±Infinity) with
    /// NSNull so the result is safe to hand to `JSONSerialization`. Other
    /// values pass through unchanged.
    ///
    /// [T-ios-browseruse-sanitize-recursion] Bounded by `maxSanitizeDepth`:
    /// past the cap the subtree is replaced with a readable marker instead of
    /// being walked. A stack overflow is a SIGSEGV on the guard page, which no
    /// `catch` can intercept, so the limit has to live inside the recursion.
    static func sanitizeForJSON(_ value: Any, depth: Int = 0) -> Any {
        if depth > maxSanitizeDepth {
            return sanitizeTruncationMarker
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[k] = sanitizeForJSON(v, depth: depth + 1) }
            return out
        }
        if let array = value as? [Any] {
            return array.map { sanitizeForJSON($0, depth: depth + 1) }
        }
        if let number = value as? NSNumber {
            // CFNumber represents Bool as a distinct type; leave booleans
            // alone. For floats, swap non-finite values for null.
            let typeID = CFNumberGetType(number as CFNumber)
            if typeID == .float32Type || typeID == .float64Type || typeID == .cgFloatType {
                let d = number.doubleValue
                if !d.isFinite { return NSNull() }
            }
            return number
        }
        return value
    }

    /// Format a JSON result dict from browser JS into human-readable lines.
    static func formatJSONResult(_ json: [String: Any]) -> String {
        var lines: [String] = []

        // Click results
        if json["clicked"] as? Bool == true {
            let tag = json["tag"] as? String ?? "?"
            lines.append("Clicked <\(tag)>")
            if let x = json["x"], let y = json["y"] {
                lines.append("  Position: (\(x), \(y))")
            }
            if let text = json["text"] as? String, !text.isEmpty {
                lines.append("  Text: \(text.prefix(200))")
            }
        }
        // Type results
        else if json["typed"] as? Bool == true {
            let sel = json["selector"] as? String ?? "?"
            let len = json["length"] as? Int ?? 0
            lines.append("Typed \(len) chars into \(sel)")
        }
        // Scroll results
        else if json["scrolled"] as? Bool == true {
            let dir = json["direction"] as? String ?? "?"
            let amt = json["amount"] as? Int ?? 0
            lines.append("Scrolled \(dir) \(amt)px")
            if let y = json["scrollY"] { lines.append("  Scroll Y: \(y)") }
            if let h = json["scrollHeight"] { lines.append("  Page height: \(h)") }
            if let vh = json["viewportHeight"] { lines.append("  Viewport height: \(vh)") }
        }
        // Scroll to element
        else if let sel = json["scrolledTo"] as? String {
            let tag = json["tag"] as? String ?? "?"
            lines.append("Scrolled to <\(tag)> (\(sel))")
        }
        // Hover results
        else if json["hovered"] as? Bool == true {
            let tag = json["tag"] as? String ?? "?"
            lines.append("Hovered <\(tag)>")
            if let text = json["text"] as? String, !text.isEmpty {
                lines.append("  Text: \(text.prefix(200))")
            }
        }
        // getText results
        else if let text = json["text"] as? String, json["length"] != nil {
            if let title = json["title"] as? String, !title.isEmpty {
                lines.append("Title: \(title)")
            }
            let len = json["length"] as? Int ?? text.count
            lines.append("Text (\(len) chars):")
            lines.append(String(text.prefix(10000)))
        }
        // findElements results
        else if let count = json["count"] as? Int, let elements = json["elements"] as? [[String: Any]] {
            let shown = json["shown"] as? Int ?? elements.count
            lines.append("Found \(count) element(s) (showing \(shown)):")
            for el in elements {
                let idx = el["index"] as? Int ?? 0
                let tag = el["tag"] as? String ?? "?"
                let text = (el["text"] as? String ?? "").prefix(80)
                var desc = "  [\(idx)] <\(tag)>"
                if let id = el["id"] as? String, !id.isEmpty { desc += " #\(id)" }
                if !text.isEmpty { desc += " \"\(text)\"" }
                if let href = el["href"] as? String, !href.isEmpty { desc += " → \(href)" }
                lines.append(desc)
            }
        }
        // getPageInfo / generic
        else {
            // Fallback: format each key-value pair
            for (key, value) in json.sorted(by: { $0.key < $1.key }) {
                lines.append("  \(key): \(value)")
            }
        }

        return lines.joined(separator: "\n")
    }
}
