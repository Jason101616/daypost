import Foundation
import LocalJournalCore
import SwiftUI



struct JournalSuggestion: Identifiable {
    var title: String
    var systemImage: String
    var snippet: String

    var id: String {
        title
    }
}


struct DailyPromptCard: View {
    var prompt: DailyPrompt
    var onInsert: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "quote.opening")
                .font(.headline)
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text("Daily Prompt")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                Text(prompt.question)
                    .font(.body.weight(.regular))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button {
                onInsert()
            } label: {
                Label("Insert", systemImage: "text.badge.plus")
            }
            .controlSize(.small)
            .accessibilityLabel("Insert Daily Prompt")
            .accessibilityIdentifier("entry-tools-insert-daily-prompt")
        }
    }
}

/// Today's prompt, offered inside a new or empty entry for today instead of
/// on a separate tab (issue #7). It can be answered, swapped, or hidden.
struct TodayPromptCard: View {
    var prompt: DailyPrompt
    var onAnswer: () -> Void
    var onAnother: () -> Void
    var onHide: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "quote.opening")
                    .foregroundStyle(Color.accentColor)
                Text("Today's prompt")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    onHide()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide today's prompt")
                .accessibilityIdentifier("today-prompt-hide")
            }
            Button {
                onAnswer()
            } label: {
                Text(prompt.question)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(prompt.question)
            .accessibilityHint("Starts your entry with this question")
            .accessibilityIdentifier("today-prompt-question")
            HStack(spacing: 16) {
                Button("Answer", action: onAnswer)
                    .accessibilityIdentifier("today-prompt-answer")
                Button("Another", action: onAnother)
                    .accessibilityIdentifier("today-prompt-another")
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderless)
        }
        .padding(12)
        .background(
            Color.accentColor.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("today-prompt-card")
    }
}

struct OnThisDayCard: View {
    var entries: [JournalEntry]
    var onSelect: (JournalEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4.5) {
            HStack(alignment: .firstTextBaseline) {
                Label("On This Day", systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("\(entries.count) memories")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 4) {
                ForEach(entries) { entry in
                    Button {
                        onSelect(entry)
                    } label: {
                        OnThisDayRow(entry: entry)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(
                        "entry-tools-memory-\(entry.sidecar.logicalEntryID?.description ?? entry.id)"
                    )
                }
            }
        }
    }
}

struct OnThisDayRow: View {
    var entry: JournalEntry

    private var year: String {
        String(Calendar.current.component(.year, from: entry.date))
    }

    private var summary: String {
        let mediaCount = entry.sidecar.mediaRefs.count
        var parts: [String] = []
        if mediaCount > 0 {
            parts.append("\(mediaCount) media")
        }
        return parts.isEmpty ? "Saved entry" : parts.joined(separator: " • ")
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(year)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .leading)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(entry.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if !entry.excerpt.isEmpty {
                    Text(entry.excerpt)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 0)

            Text(summary)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(4.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cornerRadius(6)
        .overlay(
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .frame(height: 0.35),
            alignment: .bottom
        )
    }
}

struct DayWorkflowView: View {
    var hasText: Bool
    var isStarred: Bool
    var visibleMediaCount: Int
    var streakSummary: JournalStreakSummary
    var syncReady: Bool
    var allowsMediaRefresh: Bool
    var isLoadingMedia: Bool
    var mediaRefreshSummary: String
    var onInsertRecap: () -> Void
    var onRefreshMedia: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    WorkflowStatusPill(
                        value: hasText ? "Written" : "Draft",
                        systemImage: hasText ? "checkmark.circle.fill" : "square.and.pencil",
                        tint: hasText ? .green : .secondary
                    )
                    if isStarred {
                        WorkflowStatusPill(
                            value: "Starred",
                            systemImage: "star.fill",
                            tint: .yellow
                        )
                    }
                    WorkflowStatusPill(
                        value: "\(visibleMediaCount) media",
                        systemImage: visibleMediaCount > 0 ? "photo.on.rectangle" : "photo",
                        tint: visibleMediaCount > 0 ? .blue : .secondary
                    )
                    WorkflowStatusPill(
                        value: streakSummary.currentStreakLabel,
                        systemImage: streakSummary.currentStreak > 0 ? "flame.fill" : "flame",
                        tint: streakSummary.currentStreak > 0 ? .orange : .secondary
                    )
                    if !syncReady {
                        WorkflowStatusPill(
                            value: "Check folder",
                            systemImage: "exclamationmark.icloud.fill",
                            tint: .orange
                        )
                    }
                    if isLoadingMedia {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refreshing")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.6)
                        .background(Capsule().fill(Color.secondary.opacity(0.06)))
                    }
                }
            }

            HStack(spacing: 4) {
                Label(nextStep.title, systemImage: nextStep.systemImage)
                    .labelStyle(.titleAndIcon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(nextStep.tint)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 0)
                Button {
                    onInsertRecap()
                } label: {
                    Label("Recap", systemImage: "sparkles")
                }
                .buttonStyle(.plain)
                .journalPillButton()
                .accessibilityIdentifier("entry-tools-insert-recap")
                Button {
                    onRefreshMedia()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoadingMedia || !allowsMediaRefresh)
                .buttonStyle(.plain)
                .journalPillButton(isEnabled: !isLoadingMedia && allowsMediaRefresh)
                .accessibilityIdentifier("entry-tools-refresh-media")
            }

            if shouldShowMediaRefreshSummary {
                Text(mediaRefreshSummary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.top, 1)
    }

    private var nextStep: WorkflowNextStep {
        if !syncReady {
            return WorkflowNextStep(
                title: "Check journal folder",
                systemImage: "exclamationmark.icloud",
                tint: .orange
            )
        }
        if !hasText {
            return WorkflowNextStep(
                title: "Write a few notes",
                systemImage: "square.and.pencil",
                tint: .accentColor
            )
        }
        if isLoadingMedia {
            return WorkflowNextStep(
                title: "Refreshing media",
                systemImage: "photo.on.rectangle.angled",
                tint: .secondary
            )
        }
        return WorkflowNextStep(
            title: "Ready",
            systemImage: "checkmark.circle.fill",
            tint: .green
        )
    }

    private var shouldShowMediaRefreshSummary: Bool {
        !syncReady || isLoadingMedia || visibleMediaCount == 0
    }
}

private struct WorkflowNextStep {
    var title: String
    var systemImage: String
    var tint: Color
}

struct DraftStatsView: View {
    var characterCount: Int
    var nonEmptyLineCount: Int

    var body: some View {
        HStack(spacing: 8) {
            DraftStatLabel(value: "\(characterCount)", title: "chars", systemImage: "textformat.size")
            DraftStatLabel(value: "\(nonEmptyLineCount)", title: "lines", systemImage: "list.bullet")
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }
}

private struct DraftStatLabel: View {
    var value: String
    var title: String
    var systemImage: String

    var body: some View {
        Label {
            Text("\(value) \(title)")
                .lineLimit(1)
        } icon: {
            Image(systemName: systemImage)
        }
    }
}

struct WorkflowStatusPill: View {
    var value: String
    var systemImage: String
    var tint: Color

    var body: some View {
        Label(value, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.6)
            .background(
                Capsule()
                    .fill(tint.opacity(0.07))
            )
            .overlay(
                Capsule()
                    .stroke(tint.opacity(0.12), lineWidth: 0.18)
            )
    }
}

enum JournalPrompt: String, CaseIterable, Identifiable {
    case recap
    case highlights
    case places
    case people
    case food
    case details
    case reflection

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recap:
            return "Daily Recap"
        case .highlights:
            return "Highlights"
        case .places:
            return "Places"
        case .people:
            return "People"
        case .food:
            return "Food"
        case .details:
            return "Details"
        case .reflection:
            return "Reflection"
        }
    }

    var systemImage: String {
        switch self {
        case .recap:
            return "sparkles.rectangle.stack"
        case .highlights:
            return "sparkles"
        case .places:
            return "mappin.and.ellipse"
        case .people:
            return "person.2"
        case .food:
            return "fork.knife"
        case .details:
            return "list.bullet.clipboard"
        case .reflection:
            return "quote.bubble"
        }
    }

    var snippet: String {
        switch self {
        case .recap:
            return "## Best moments\n- \n\n## Route\n- \n\n## People\n- \n\n## Keepers\n- "
        case .highlights:
            return "## Highlights\n- "
        case .places:
            return "## Places\n- "
        case .people:
            return "## People\n- "
        case .food:
            return "## Food\n- "
        case .details:
            return "## Details\n- Weather:\n- Route:\n- Notes:"
        case .reflection:
            return "## Reflection\n"
        }
    }
}

struct DailyPrompt: Identifiable {
    var question: String

    var id: String {
        question
    }

    var snippet: String {
        "## Daily Prompt\n\(question)\n\n"
    }

    static func prompt(for date: Date) -> DailyPrompt {
        prompt(for: date, skipping: 0)
    }

    /// The day's stable prompt, advanced by `skipping` when the writer asks
    /// for another question.
    static func prompt(for date: Date, skipping: Int) -> DailyPrompt {
        let day = DateFormatting.dayString(from: date)
        let stableIndex = day.unicodeScalars.reduce(0) { partial, scalar in
            partial + Int(scalar.value)
        } % questions.count
        let index = (stableIndex + max(skipping, 0)) % questions.count
        return DailyPrompt(question: questions[index])
    }

    private static let questions = [
        "What detail from today would be easy to forget later?",
        "What moment made this day feel different from an ordinary day?",
        "What did you notice in the photos that deserves a sentence?",
        "Who or what shaped the mood of today?",
        "What was the best small decision you made today?",
        "What place, route, or stop is worth remembering?",
        "What surprised you today?",
        "What do you want your future self to know about today?",
        "What did you keep coming back to in your mind?",
        "What would you title today's story?"
    ]
}
