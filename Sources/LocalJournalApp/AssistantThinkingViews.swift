// Written for Daypost, after OpenMinis's ThinkingRulesSection and
// ThinkingRuleEditorView (https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// how hard the Assistant thinks by default, and the user's rules for how an
// OpenAI-compatible endpoint is asked to think (first match wins, above the
// built-in rules), with what a model would be sent.
import SwiftUI
import LocalJournalCore

struct AssistantThinkingView: View {
    @State private var level = AssistantHub.shared.preferences.thinkingLevel
    @State private var editing: AssistantThinkingRule?
    @State private var tryModel = DiaryAISettings.shared.model
    private var rules: AssistantThinkingRules { AssistantHub.shared.thinkingRules }

    var body: some View {
        List {
            Section {
                Picker("Default thinking", selection: $level) {
                    ForEach(AssistantThinkingLevel.allCases, id: \.self) { Text(AssistantThinkingCopy.name($0)).tag($0) }
                }
                .onChange(of: level) { _, new in AssistantHub.shared.preferences.thinkingLevel = new }
                .accessibilityIdentifier("thinking-default")
            } footer: {
                Text("More thinking can give better answers to harder questions, and takes longer and uses more tokens. Each chat can change it in its ⋯ menu. Levels a model does not support are lowered to its highest.")
            }
            Section {
                ForEach(rules.rules) { rule in
                    Button {
                        editing = rule
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.pattern.isEmpty ? "All models" : rule.pattern).foregroundStyle(.primary)
                            Text(rule.format.label + (rule.format.needsPath ? " · \(rule.path)" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in offsets.map { rules.rules[$0].id }.forEach(rules.delete) }
                .onMove { rules.move(from: $0, to: $1) }
                Button("Add Rule") { editing = AssistantThinkingRule() }
                    .accessibilityIdentifier("thinking-add-rule")
            } header: {
                Text("Rules for OpenAI-compatible servers")
            } footer: {
                Text("For a server or model that expects thinking asked another way. The first rule whose pattern matches the model id is used, before Daypost's built-in rules. * matches anything.")
            }
            Section("Try a model") {
                TextField("Model id", text: $tryModel)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Text("Sends: " + AssistantThinkingRules.describe(modelID: tryModel, level: level))
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("thinking-sends")
            }
        }
        .navigationTitle("Thinking")
        .sheet(item: $editing) { rule in
            AssistantThinkingRuleEditor(rule: rule) { saved in
                if let saved { rules.save(saved) }
                editing = nil
            }
        }
    }
}

private struct AssistantThinkingRuleEditor: View {
    @State var rule: AssistantThinkingRule
    var onDone: (AssistantThinkingRule?) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Model pattern, e.g. qwen3-*", text: $rule.pattern)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityIdentifier("thinking-rule-pattern")
                } footer: {
                    Text("Leave empty for every model of the server.")
                }
                Section {
                    Picker("Send", selection: $rule.format) {
                        ForEach(AssistantThinkingRule.Format.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    if rule.format.needsPath {
                        TextField("Field, e.g. enable_thinking", text: $rule.path)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                    if rule.format == .reasoningEffort || rule.format == .reasoningEffortNested {
                        TextField("Value for off (optional), e.g. none", text: $rule.offValue)
                            .autocorrectionDisabled()
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                    }
                }
            }
            .navigationTitle("Thinking Rule")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone(nil) } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onDone(rule) }
                        .disabled(rule.format.needsPath && rule.path.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

enum AssistantThinkingCopy {
    static func name(_ level: AssistantThinkingLevel) -> String {
        switch level {
        case .off: "Off"
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        case .xhigh: "Extra high"
        case .max: "Max"
        }
    }
}
