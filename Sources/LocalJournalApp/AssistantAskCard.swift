// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Views/Chat/UserAskCardView.swift`: the user_ask card as a wizard, one
// question at a time with its header chip and "n of m", options (the first
// marked Recommended, multi-select ticks), Other and a note, "You decide",
// a confirm's Cancel / Allow tinted by risk with its impact line, Previous,
// Next / Submit, a countdown, and closing the card. Adapted for Daypost:
// SwiftUI on the chat's `PendingAsk`; no notification actions or dictation.
import LocalJournalCore
import SwiftUI

struct AssistantAskCard: View {
    let chat: AssistantChat
    let ask: PendingAsk
    @State private var other = ""
    @State private var note = ""

    private var index: Int { ask.currentIndex }
    private var question: UserAskQuestion { ask.questions[index] }
    private var answer: UserAskAnswer { ask.answers[index] }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if let header = question.header {
                    Text(header).font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                }
                if ask.questions.count > 1 {
                    Text("\(index + 1) of \(ask.questions.count)").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let expires = ask.expiresAt {
                    Text(timerInterval: Date()...max(Date(), expires), countsDown: true)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(maxWidth: 60, alignment: .trailing)
                }
                Button {
                    chat.dismissAsk()
                } label: {
                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("ask-close")
            }
            Text(question.question).font(.headline)
            switch question.type {
            case .confirm: confirm
            case .options: options
            }
        }
        .padding()
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(tint.opacity(question.type == .confirm ? 0.6 : 0.2)))
        .onChange(of: index, initial: true) { _, _ in
            other = answer.otherText ?? ""
            note = answer.note ?? ""
        }
        .accessibilityIdentifier("assistant-ask-card")
    }

    private var tint: Color {
        guard question.type == .confirm else { return .accentColor }
        return question.risk == .high ? .red : .orange
    }

    @ViewBuilder private var confirm: some View {
        if let impact = question.impact {
            Label(impact, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(tint)
        }
        TextField("Add a note (optional)", text: $note)
            .textFieldStyle(.roundedBorder)
            .onChange(of: note) { _, text in change { $0.note = text } }
        HStack {
            if PendingAsk.showsPrevious(at: index) { previousButton }
            Spacer()
            Button("Cancel", role: .cancel) { decide(.deny) }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("ask-deny")
            Button("Allow") { decide(.approve) }
                .buttonStyle(.borderedProminent).tint(tint)
                .accessibilityIdentifier("ask-allow")
        }
    }

    @ViewBuilder private var options: some View {
        if let choices = question.options {
            ForEach(Array(choices.enumerated()), id: \.offset) { offset, option in
                Button {
                    change { answer in
                        answer.delegated = false
                        if question.multiSelect {
                            if let at = answer.selected.firstIndex(of: offset) { answer.selected.remove(at: at) } else { answer.selected.append(offset) }
                        } else {
                            answer.selected = [offset]
                            answer.otherText = nil
                        }
                    }
                    if !question.multiSelect { other = "" }
                } label: {
                    HStack(alignment: .top) {
                        Image(systemName: answer.selected.contains(offset)
                              ? (question.multiSelect ? "checkmark.square.fill" : "largecircle.fill.circle")
                              : (question.multiSelect ? "square" : "circle"))
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(option.label)
                                if offset == 0 {
                                    Text("Recommended").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                            if let detail = option.description {
                                Text(detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("ask-option-\(offset)")
            }
        }
        TextField(question.isOpenEnded ? "Your answer" : "Other", text: $other, axis: .vertical)
            .textFieldStyle(.roundedBorder)
            .onChange(of: other) { _, text in
                change { answer in
                    answer.otherText = text.isEmpty ? nil : text
                    if !text.isEmpty { answer.delegated = false }
                    if !text.isEmpty, !question.multiSelect { answer.selected = [] }
                }
            }
            .accessibilityIdentifier("ask-other")
        if !question.isOpenEnded {
            TextField("Add a note (optional)", text: $note)
                .textFieldStyle(.roundedBorder)
                .onChange(of: note) { _, text in change { $0.note = text.isEmpty ? nil : text } }
        }
        HStack {
            if PendingAsk.showsPrevious(at: index) { previousButton }
            Button("You decide") {
                change { answer in
                    answer.delegated = true
                    answer.selected = []
                    answer.otherText = nil
                }
                chat.submitAsk(index)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("ask-delegate")
            Spacer()
            Button(isLast ? "Submit" : "Next") { chat.submitAsk(index) }
                .buttonStyle(.borderedProminent)
                .disabled(!answer.isComplete(for: question))
                .accessibilityIdentifier("ask-submit")
        }
    }

    /// Submit when every other question is in, as upstream labels it.
    private var isLast: Bool {
        ask.questions.indices.allSatisfy { $0 == index || ask.submitted.contains($0) }
    }

    private var previousButton: some View {
        Button("Previous") { chat.updateAsk { _ = $0.goTo(index - 1, now: Date()) } }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("ask-previous")
    }

    private func change(_ update: (inout UserAskAnswer) -> Void) {
        let at = index
        chat.updateAsk { ask in
            var answer = ask.answers[at]
            update(&answer)
            ask.setAnswer(answer, at: at)
        }
    }

    private func decide(_ choice: UserAskConfirmChoice) {
        change { $0.confirmChoice = choice }
        chat.submitAsk(index)
    }
}
