// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Views/Chat/UsageStatsView.swift`: the Assistant's token use per model,
// with upstream's sections, rows and wording.
import LocalJournalCore
import SwiftUI

struct AssistantUsageView: View {
    @State private var stats: AssistantUsageStats?

    var body: some View {
        List {
            if let stats, stats.models.isEmpty {
                Section {
                    Text("No usage data yet. Start a conversation to see token statistics here.")
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("usage-empty")
            } else if let stats {
                Section("Total Usage") {
                    LabeledContent("Total Input (incl. Cache)", value: Self.count(stats.allInput))
                    LabeledContent("Output Tokens", value: Self.count(stats.output))
                    if stats.cacheRead > 0 { LabeledContent("Cache Read", value: Self.count(stats.cacheRead)) }
                    if stats.cacheWrite > 0 { LabeledContent("Cache Creation", value: Self.count(stats.cacheWrite)) }
                    if let rate = stats.cacheHitRate { LabeledContent("Cache Hit Rate", value: String(format: "%.1f%%", rate)) }
                }
                Section {
                    ForEach(stats.models) { model in
                        DisclosureGroup {
                            LabeledContent("Input", value: Self.count(model.input))
                            LabeledContent("Output", value: Self.count(model.output))
                            if model.cacheRead > 0 { LabeledContent("Cache Read", value: Self.count(model.cacheRead)) }
                            if model.cacheWrite > 0 { LabeledContent("Cache Creation", value: Self.count(model.cacheWrite)) }
                            if let rate = model.cacheHitRate { LabeledContent("Cache Hit Rate", value: String(format: "%.1f%%", rate)) }
                            LabeledContent("Daily Avg", value: Self.count(model.dailyAverage))
                            LabeledContent("Per-Session Avg", value: Self.count(model.perChatAverage))
                            LabeledContent("Sessions", value: "\(model.chats.count)")
                            LabeledContent("Active Days", value: "\(model.days.count)")
                        } label: {
                            HStack {
                                Text(model.model).lineLimit(1)
                                Spacer()
                                Text("\(Self.count(model.allInput)) / \(Self.count(model.output))")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("usage-model-\(model.model)")
                    }
                } header: {
                    Text("Models")
                } footer: {
                    Text("Counted from the replies in your chats on this device, as each provider reported them. Deleting a chat removes its usage.")
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Usage")
        .task {
            let store = AssistantHub.shared.store
            stats = await Task.detached { AssistantUsageStats(store.loadAll()) }.value
        }
    }

    static func count(_ value: Int) -> String { TokenCount.short(value) }
}
