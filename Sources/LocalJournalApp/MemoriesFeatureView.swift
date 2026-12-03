import Foundation
import LocalJournalCore
import SwiftUI

struct MacTodaySidebarView: View {
    var anchorDate: Date
    var sections: [EntryMonthSection]
    var streakSummary: JournalStreakSummary
    var onSelectEntry: (JournalEntry) -> Void

    private var entries: [JournalEntry] {
        sections.flatMap { $0.entries }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("On This Day")
                            .font(JournalTypography.timelineTitle)
                        Text(Self.monthDayFormatter.string(from: anchorDate))
                            .font(JournalTypography.railCount.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.secondary.opacity(0.10), in: Capsule())
                        Spacer(minLength: 0)
                    }

                    if entries.isEmpty {
                        Text("No memories for this date.")
                            .font(JournalTypography.timelineExcerpt)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(Array(entries.prefix(4))) { entry in
                                    Button {
                                        onSelectEntry(entry)
                                    } label: {
                                        MacTodaySidebarFeaturedCard(
                                            entry: entry,
                                            anchorDate: anchorDate
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }

                MacTodayPromptCard()
                MacTodayStreakCard(summary: streakSummary)
            }
            .padding(12)
            .padding(.bottom, 16)
        }
    }

    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter
    }()
}

private struct MacTodaySidebarFeaturedCard: View {
    var entry: JournalEntry
    var anchorDate: Date

    private var firstRef: MediaRef? {
        entry.sidebarPreviewMediaRefs.first
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let firstRef {
                    AssetThumbnailView(ref: firstRef, quality: .timeline, showsAvailabilityBadge: false)
                } else {
                    LinearGradient(
                        colors: [Color.secondary.opacity(0.20), Color.secondary.opacity(0.08)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
            }
            .frame(width: 166, height: 116)
            .clipped()

            LinearGradient(
                colors: [.clear, .black.opacity(0.66)],
                startPoint: .center,
                endPoint: .bottom
            )

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.displayTitle ?? entry.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(yearDistanceLabel(from: entry.date, to: anchorDate))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.82))
            }
            .padding(9)
        }
        .frame(width: 166, height: 116)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.14), lineWidth: 0.6)
        )
    }

    private func yearDistanceLabel(from entryDate: Date, to anchorDate: Date) -> String {
        let calendar = Calendar.current
        let anchorYear = calendar.component(.year, from: anchorDate)
        let entryYear = calendar.component(.year, from: entryDate)
        let distance = anchorYear - entryYear
        if distance == 1 { return "1 year ago" }
        if distance > 1 { return "\(distance) years ago" }
        return "This year"
    }
}

private struct MacTodayPromptCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Daily Prompt")
                .font(JournalTypography.timelineMeta.weight(.semibold))
                .foregroundStyle(.secondary)
            Text("What do you want to remember about today?")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color.accentColor.opacity(0.82), in: RoundedRectangle(cornerRadius: 7))
        }
    }
}

private struct MacTodayStreakCard: View {
    var summary: JournalStreakSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("Streak")
                .font(JournalTypography.timelineMeta.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 4) {
                Text("Current Streak")
                    .font(JournalTypography.railCount)
                    .foregroundStyle(.secondary)
                Text("\(summary.currentStreak)")
                    .font(.system(size: 28, weight: .semibold))
                Text("Longest: \(summary.longestStreakLabel)")
                    .font(JournalTypography.railCount)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct MacTodayMemoryDetailView: View {
    var anchorDate: Date
    var sections: [EntryMonthSection]
    var points: [EntryMapPoint]
    var onSelectEntry: (JournalEntry) -> Void

    private var entryCount: Int {
        sections.reduce(0) { $0 + $1.entries.count }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                dateStrip

                JournalMapPanel(
                    points: points,
                    selectedDate: anchorDate,
                    onSelectEntry: onSelectEntry
                )
                .frame(maxWidth: 780)
                .frame(height: 118)

                if sections.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No On This Day entries")
                            .font(.headline)
                        Text("Entries from this date will appear here.")
                            .font(JournalTypography.timelineExcerpt)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 20)
                } else {
                    ForEach(sections) { section in
                        MacTodayMemorySection(
                            section: section,
                            anchorDate: anchorDate,
                            onSelectEntry: onSelectEntry
                        )
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var dateStrip: some View {
        HStack(spacing: 10) {
            Image(systemName: "chevron.left")
                .font(JournalTypography.chromeIcon)
                .foregroundStyle(.secondary)
            Text(Self.monthDayFormatter.string(from: anchorDate))
                .font(JournalTypography.railTitle.weight(.semibold))
                .frame(maxWidth: .infinity)
            Image(systemName: "chevron.right")
                .font(JournalTypography.chromeIcon)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: 780)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.secondary.opacity(0.08), lineWidth: 0.6)
        )
        .accessibilityLabel("On This Day \(entryCount) entries")
    }

    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMMM d"
        return formatter
    }()
}

private struct MacTodayMemorySection: View {
    var section: EntryMonthSection
    var anchorDate: Date
    var onSelectEntry: (JournalEntry) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text(section.title)
                    .font(JournalTypography.timelineTitle)
                    .padding(.top, 4)
                ForEach(section.entries) { entry in
                    Button {
                        onSelectEntry(entry)
                    } label: {
                        MacTodayMemoryCard(entry: entry)
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(width: 330, alignment: .leading)

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Text(Self.yearFormatter.string(from: section.entries.first?.date ?? anchorDate))
                    .font(JournalTypography.railCount.weight(.semibold))
                    .foregroundStyle(.secondary)
                Circle()
                    .fill(Color.accentColor.opacity(0.80))
                    .frame(width: 7, height: 7)
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: 780, alignment: .leading)
        .padding(.top, 6)
    }

    private static let yearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy"
        return formatter
    }()
}

private struct MacTodayMemoryCard: View {
    var entry: JournalEntry

    var body: some View {
        let mediaSummary = entry.sidebarMediaSummary
        let previewRefs = Array(mediaSummary.previewRefs.prefix(4))

        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                if let title = entry.displayTitle {
                    Text(title)
                        .font(JournalTypography.timelineTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                if !entry.excerpt.isEmpty {
                    Text(entry.excerpt)
                        .font(JournalTypography.timelineExcerpt)
                        .foregroundStyle(.primary.opacity(0.82))
                        .lineLimit(6)
                }
            }

            if !previewRefs.isEmpty {
                MemoryCardMediaGrid(refs: previewRefs)
                    .frame(height: previewRefs.count == 1 ? 170 : 210)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 4) {
                Text(Self.cardDateFormatter.string(from: entry.date))
                Text("·")
                Text("Journal")
                    .foregroundStyle(Color.accentColor)
                if mediaSummary.totalMediaCount > 0 {
                    Text("·")
                    Text("\(mediaSummary.totalMediaCount) media")
                }
            }
            .font(.system(size: 10.5, weight: .regular))
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(10)
        .frame(width: 330, alignment: .leading)
        .background(Color.secondary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.08), lineWidth: 0.6)
        )
    }

    private static let cardDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a · EEEE, MMM d, yyyy"
        return formatter
    }()
}

private struct MemoryCardMediaGrid: View {
    var refs: [MediaRef]

    var body: some View {
        GeometryReader { proxy in
            let spacing: CGFloat = 1
            let width = proxy.size.width
            let height = proxy.size.height
            if refs.count == 1, let first = refs.first {
                memoryTile(first)
                    .frame(width: width, height: height)
            } else {
                VStack(spacing: spacing) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: spacing) {
                            ForEach(0..<2, id: \.self) { column in
                                let index = row * 2 + column
                                if index < refs.count {
                                    memoryTile(refs[index])
                                } else {
                                    Rectangle()
                                        .fill(Color.secondary.opacity(0.06))
                                }
                            }
                        }
                    }
                }
                .frame(width: width, height: height)
            }
        }
    }

    private func memoryTile(_ ref: MediaRef) -> some View {
        ZStack(alignment: .bottomLeading) {
            AssetThumbnailView(ref: ref, quality: .grid, showsAvailabilityBadge: false)
            LinearGradient(
                colors: [.clear, .black.opacity(0.44)],
                startPoint: .center,
                endPoint: .bottom
            )
            if ref.mediaType == .video {
                Image(systemName: "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(5)
            }
        }
        .clipped()
    }
}
