// Written for Daypost, after OpenMinis's ProviderQuotaSection and
// QuotaDetailSheet (https://github.com/OpenMinis/OpenMinis, GPL-3.0): the
// balance or quota the provider reports for the Assistant's API key.
import SwiftUI
import LocalJournalCore

struct AssistantQuotaView: View {
    private var quota: AssistantQuota { AssistantHub.shared.quota }
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            switch quota.state {
            case .noConnection:
                Section { Text("Set up the Assistant's model service first.").foregroundStyle(.secondary) }
                    .accessibilityIdentifier("quota-no-connection")
            case .unsupported(let reason), .failed(let reason):
                Section { Text(reason).foregroundStyle(.secondary) }
                    .accessibilityIdentifier("quota-message")
            case .loading:
                Section { ProgressView() }
            case .shown(_, _, let lines, let updated, let source):
                Section {
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            LabeledContent(line.title) {
                                Text(line.value).foregroundStyle(AssistantQuotaTone.color(line.tone))
                            }
                            if let detail = line.detail {
                                Text(detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } footer: {
                    Text("Reported by the provider (\(source)), \(updated.formatted(.relative(presentation: .named))). Daypost asks at most every 10 minutes, only with the key you gave it.")
                }
                .accessibilityIdentifier("quota-lines")
            }
            if let consoleURL = quota.consoleURL {
                Section {
                    Button("Open the Provider's Usage Page") { openURL(consoleURL) }
                }
            }
        }
        .navigationTitle("Balance & Quota")
        .refreshable { await AssistantHub.shared.refreshQuota(forced: true) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await AssistantHub.shared.refreshQuota(forced: true) }
                } label: {
                    if quota.isRefreshing { ProgressView() } else { Label("Refresh", systemImage: "arrow.clockwise") }
                }
                .accessibilityIdentifier("quota-refresh")
            }
        }
        .task { await AssistantHub.shared.refreshQuota(forced: false) }
    }
}

enum AssistantQuotaTone {
    /// Upstream's colours: never green for a balance, orange low, red out.
    static func color(_ tone: String) -> Color {
        switch tone {
        case "healthy": .green
        case "caution": .orange
        case "critical": .red
        case "muted": .secondary
        default: .primary
        }
    }
}
