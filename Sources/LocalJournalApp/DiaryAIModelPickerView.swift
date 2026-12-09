// Me › AI providers › Models: every model of every provider you added, with
// search, the default marked, and a Quick Test on each; and the default model
// group, the order fallbacks are asked in. Laid out after OpenMinis's
// UnifiedModelPicker, ModelGroupsView/ModelGroupDetailView and
// ModelQuickTestSheet (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// written for Daypost on its own AI settings. Search ranks with upstream's
// ModelSearchScorer; Quick Test goes through the OpenMinis bridge.
import LocalJournalCore
import SwiftUI

struct DiaryAIModelPickerView: View {
    @State private var settings = DiaryAISettings.shared
    @State private var search = ""
    @State private var refreshing: Set<DiaryAIProvider> = []
    @State private var test: QuickTest?

    struct QuickTest: Identifiable {
        var provider: DiaryAIProvider
        var model: String
        var id: String { "\(provider.rawValue)/\(model)" }
    }

    var body: some View {
        Form {
            if search.isEmpty {
                Section {
                    NavigationLink {
                        DiaryAIModelGroupView()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Default").font(.body.weight(.semibold))
                                Text(groupSummary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            DiaryAIDefaultBadge()
                        }
                    }
                    .accessibilityIdentifier("ai-models-group-default")
                } header: {
                    Text("Model Groups")
                } footer: {
                    Text("The group asks its models in order and moves on when one can't answer.")
                }
            }

            ForEach(settings.connectedProviders) { provider in
                let models = matches(for: provider)
                if !models.isEmpty || search.isEmpty {
                    Section {
                        ForEach(models, id: \.self) { model in
                            modelRow(model, provider: provider)
                        }
                    } header: {
                        HStack {
                            Text(settings.label(for: provider))
                            Spacer()
                            if refreshing.contains(provider) {
                                ProgressView().controlSize(.small)
                            } else {
                                Button("Refresh") { refresh(provider) }
                                    .font(.caption)
                                    .accessibilityIdentifier("ai-models-refresh-\(provider.rawValue)")
                            }
                        }
                    }
                }
            }

            if !search.isEmpty, settings.connectedProviders.allSatisfy({ matches(for: $0).isEmpty }) {
                Text("No model matches “\(search)”.")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("ai-models-no-match")
            }
        }
        .formStyle(.grouped)
        .searchable(text: $search, prompt: "Search models")
        .navigationTitle("Models")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(item: $test) { item in
            DiaryAIQuickTestView(
                model: settings.setupModel(for: item.provider, startingAt: .model), modelID: item.model
            ) { test = nil }
            .aiSheetSize()
        }
    }

    private var groupSummary: String {
        settings.connectedProviders.map { "\(settings.label(for: $0)) · \(settings.model(for: $0))" }.joined(separator: " → ")
    }

    /// The provider's models, best match first; without a search, the chosen
    /// one first and the rest as the provider listed them.
    private func matches(for provider: DiaryAIProvider) -> [String] {
        let chosen = settings.model(for: provider)
        var models = settings.knownModels(for: provider)
        if !models.contains(chosen) { models.insert(chosen, at: 0) }
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return [chosen] + models.filter { $0 != chosen } }
        let label = settings.label(for: provider)
        let scored: [(model: String, score: Int)] = models.map { model in
            (model, ModelSearchScorer.bestScore(of: [model, label], query: query))
        }
        let hits = scored.filter { $0.score > 0 }
        let ranked = hits.sorted { lhs, rhs in
            lhs.score == rhs.score ? lhs.model < rhs.model : lhs.score > rhs.score
        }
        return ranked.map(\.model)
    }

    private func modelRow(_ model: String, provider: DiaryAIProvider) -> some View {
        let isChosen = model == settings.model(for: provider)
        let isDefault = isChosen && provider == settings.provider
        return HStack(spacing: 10) {
            Button {
                settings.choose(model, for: provider)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isChosen ? Color.accentColor : Color.secondary)
                    Text(model).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if isDefault { DiaryAIDefaultBadge() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("ai-models-pick-\(provider.rawValue)-\(model)")
            Button {
                test = QuickTest(provider: provider, model: model)
            } label: {
                Image(systemName: "bolt.horizontal.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Quick Test \(model)")
            .accessibilityIdentifier("ai-models-test-\(provider.rawValue)-\(model)")
        }
    }

    private func refresh(_ provider: DiaryAIProvider) {
        refreshing.insert(provider)
        Task {
            await settings.refreshModels(for: provider)
            refreshing.remove(provider)
        }
    }
}

/// The default group: its members in the order they are asked, each one's
/// Quick Test, and what each may be sent when it is a fallback.
struct DiaryAIModelGroupView: View {
    @State private var settings = DiaryAISettings.shared
    @State private var results: [DiaryAIProvider: DiaryAIQuickTest] = [:]
    @State private var testing: Set<DiaryAIProvider> = []

    var body: some View {
        Form {
            Section {
                ForEach(Array(settings.connectedProviders.enumerated()), id: \.element) { index, provider in
                    member(provider, position: index + 1)
                }
                .onMove { source, destination in
                    var providers = settings.connectedProviders
                    providers.move(fromOffsets: source, toOffset: destination)
                    settings.reorder(providers)
                }
            } header: {
                Text("Members · Fallback")
            } footer: {
                Text("The first member is the default. When it can't answer (key refused, out of quota, busy or offline), the next member you allowed for that kind of request is asked. Drag to change the order.")
            }

            Section {
                Button(testing.isEmpty ? "Test Every Member" : "Testing…") { testAll() }
                    .disabled(!testing.isEmpty || settings.connectedProviders.isEmpty)
                    .accessibilityIdentifier("ai-group-test")
            } footer: {
                Text("Sends one short hello to each model, not your journal.")
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Default")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if settings.connectedProviders.count > 1 { EditButton() } }
        #endif
    }

    private func member(_ provider: DiaryAIProvider, position: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(position).").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Text(settings.label(for: provider)).font(.body.weight(.semibold))
                Spacer()
                if position == 1 { DiaryAIDefaultBadge() }
            }
            Text(settings.model(for: provider)).font(.caption.monospaced()).foregroundStyle(.secondary)
            if position > 1 {
                Text(uses(provider)).font(.caption).foregroundStyle(.secondary)
            }
            if testing.contains(provider) {
                ProgressView().controlSize(.small)
            } else if let result = results[provider] {
                switch result.result {
                case .success:
                    Label(String(format: "Answered in %.1f s", result.seconds), systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(DiaryAIColors.good)
                case let .failure(failure):
                    Label(
                        failure.error.message(providerName: settings.label(for: provider), model: settings.model(for: provider)),
                        systemImage: "exclamationmark.circle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DiaryAIColors.bad)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ai-group-member-\(provider.rawValue)")
    }

    private func uses(_ provider: DiaryAIProvider) -> String {
        var allowed: [String] = []
        if settings.hasConsented(provider, to: nil) { allowed.append("drafts") }
        if TripAIPurpose.allCases.contains(where: { settings.hasConsented(provider, to: $0) }) { allowed.append("trips") }
        return allowed.isEmpty
            ? "Not asked yet: allow it on its provider page"
            : "Asked for " + allowed.joined(separator: " and ")
    }

    private func testAll() {
        let members = settings.connectedProviders
        testing = Set(members)
        results = [:]
        Task {
            for provider in members {
                if let connection = settings.connection(provider, model: settings.model(for: provider)),
                   let key = settings.key(for: provider) {
                    results[provider] = try? await DiaryAISetupChecker.quickTest(connection, key)
                }
                testing.remove(provider)
            }
        }
    }
}
