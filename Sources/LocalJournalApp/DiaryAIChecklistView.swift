import LocalJournalCore
import SwiftUI

/// Add a provider, select a model, draft a day: what is done, what is next,
/// and what is still waiting.
struct DiaryAIChecklistView: View {
    var checklist: DiaryAIChecklist
    var onStep: (DiaryAIChecklist.Step) -> Void

    var body: some View {
        VStack(spacing: 8) {
            ForEach(DiaryAIChecklist.Step.allCases) { step in
                row(step, state: checklist.state(of: step))
            }
        }
    }

    private func row(_ step: DiaryAIChecklist.Step, state: DiaryAIChecklist.State) -> some View {
        Button { if state == .next { onStep(step) } } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(
                        state == .done ? DiaryAIColors.good : state == .next ? FootprintPalette.night : Color(white: 0.84)
                    )
                    if state == .done {
                        Image(systemName: "checkmark").font(.footnote.weight(.black))
                    } else {
                        Text("\(step.rawValue)").font(.footnote.weight(.black))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(checklist.title(of: step)).font(.subheadline.weight(.bold))
                    Text(checklist.detail(of: step)).font(.caption).foregroundStyle(FootprintPalette.secondary)
                }
                .multilineTextAlignment(.leading)
                Spacer()
                if state == .next {
                    Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(RoundedRectangle(cornerRadius: 14))
            .opacity(state == .locked ? 0.6 : 1)
        }
        .buttonStyle(.plain)
        .disabled(state == .locked)
        .allowsHitTesting(state == .next)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ai-checklist-step-\(step.rawValue)")
    }
}
