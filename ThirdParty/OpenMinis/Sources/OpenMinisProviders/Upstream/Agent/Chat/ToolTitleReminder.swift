// OpenMinis — https://github.com/OpenMinis/OpenMinis (commit 1a71df0)
// Copyright (C) the OpenMinis authors. Licensed under the GNU General Public
// License, version 3. Ported into Daypost; changes are recorded in
// ThirdParty/OpenMinis/UPSTREAM.md.
// Upstream path: src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift (lines 14 and 19-72 only: the ToolTitleReminder block)

import Foundation

// MARK: - [T-tool-title-reminder] Gentle one-time nudge for a missing tool_title

/// Some models skip the `tool_title` argument even though the schema marks it
/// required. The tool still runs, but its card can only show the raw command
/// (e.g. a long `ssh user@… 'cd ~/src/…'` line), which reads poorly.
///
/// The model gets a short, soft `<system-reminder>` appended to the result of
/// a titled tool that came back without a title — not every time: on the 1st,
/// 11th, 21st… such call. The counting and throttling live in
/// `ToolLoopDetector.recordToolTitle` (the loop detector's lock, warning
/// buckets and reset lifecycle); this type only holds the text and the
/// display-side helpers.
///
/// Only the model-facing copy carries it. The live tool card shows the tool's
/// own output, and the reload paths strip it with `stripForDisplay`, so the
/// user never sees the note.
enum ToolTitleReminder {
    /// Unique tag inside the reminder, so detection and stripping never touch
    /// any other `<system-reminder>` (cancel notices, offload stubs, …).
    static let marker = "[minis:tool-title-reminder]"

    static let text = "<system-reminder>\(marker) This is a soft reminder. This tool call has no `tool_title`; please include a short one next time.</system-reminder>"

    /// True when the call has no usable title: absent, not a string, or blank.
    static func isMissingTitle(_ args: [String: Any]) -> Bool {
        guard let title = args["tool_title"] as? String else { return true }
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Only tools whose schema asks for a title (built-in tools); MCP and other
    /// tools without the parameter are never "missing" one.
    static func declaresTitle(_ parameterNames: some Sequence<String>) -> Bool {
        parameterNames.contains("tool_title")
    }

    /// Append the note to a tool result's content, after the real output.
    static func appending(to content: String) -> String {
        content.isEmpty ? text : content + "\n\n" + text
    }

    private static let displayRe = try! NSRegularExpression(
        pattern: "\\n*<system-reminder>\\[minis:tool-title-reminder\\][\\s\\S]*?</system-reminder>"
    )

    /// The tool output as the user should see it: this note removed, nothing
    /// else touched (other reminders, e.g. a cancel notice, stay).
    static func stripForDisplay(_ text: String) -> String {
        guard text.contains(marker) else { return text }
        let ns = text as NSString
        return displayRe.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: ns.length), withTemplate: "")
    }
}
// END ToolTitleReminder
