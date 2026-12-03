import LocalJournalCore
import SwiftUI

/// What a new trip is asked for before any place is in it.
struct TripBrief: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var city: String
    var dayCount: Int
    var startDate: String?
    var wishes: [String]
}

/// Where, how long, what for; then plan it with AI or by hand.
struct TripCreateView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(JournalAppModel.self) private var journal
    var onSaved: (String) -> Void

    @State private var step = 0
    @State private var city = ""
    @State private var title = ""
    @State private var dayCount = 3
    @State private var hasDates = false
    @State private var start = Date()
    @State private var chosen = Set<String>()
    @State private var otherWish = ""
    @State private var completer = TripSearchCompleter(areasOnly: true)
    @State private var settings = DiaryAISettings.shared
    @State private var planning: TripBrief?
    @State private var connectingAI = false
    @State private var isSaving = false
    @State private var failed = false

    private static let wishes = [
        "Food", "Cafés", "History and temples", "Museums and art",
        "Nature", "Shopping", "Good with children", "A relaxed pace",
    ]

    private var destination: String { city.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var brief: TripBrief {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let typed = otherWish.trimmingCharacters(in: .whitespacesAndNewlines)
        return TripBrief(
            title: name.isEmpty ? destination : name, city: destination, dayCount: dayCount,
            startDate: hasDates ? TripCalendar.string(start, in: .current) : nil,
            wishes: Self.wishes.filter(chosen.contains) + (typed.isEmpty ? [] : [typed])
        )
    }

    private var hasAI: Bool {
        #if UI_TEST_SUPPORT
        if TripTestStubs.reply != nil { return true }
        #endif
        return settings.isEnabled
    }

    var body: some View {
        VStack(spacing: 0) {
            navigationBar
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch step {
                    case 0: whereStep
                    case 1: howLongStep
                    default: wishesStep
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesKeyboard(.interactively)
            footer
        }
        .background(FootprintPalette.card.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
        .sheet(item: $planning) { brief in
            TripImportView(target: nil, initialText: nil, brief: brief, onKept: { dismiss() }) { id in
                dismiss()
                onSaved(id)
            }
            .environment(journal)
            .tripSheetSize()
        }
        .sheet(isPresented: $connectingAI) { TripConnectAISheet() }
    }

    private var navigationBar: some View {
        VStack(spacing: 10) {
            HStack {
                Button(step == 0 ? "Cancel" : "Back") {
                    if step == 0 { dismiss() } else { step -= 1 }
                }
                .frame(minWidth: 60, minHeight: 44, alignment: .leading)
                .accessibilityIdentifier("trip-create-back")
                Spacer()
                Text("New trip").font(.subheadline.weight(.black)).accessibilityAddTraits(.isHeader)
                Spacer()
                Color.clear.frame(width: 60, height: 1)
            }
            .tint(TripPalette.violet)
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Capsule().fill(index <= step ? FootprintPalette.night : Color(white: 0.89)).frame(height: 4)
                }
            }
            .animation(Motion.snap, value: step)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(step + 1) of 3")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.white)
    }

    @ViewBuilder
    private var whereStep: some View {
        Text("Where to?").font(.title.weight(.black))
        TextField("City or area", text: $city)
            .textFieldStyle(.plain)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("trip-form-city")
            .onChange(of: city) { completer.search(destination, near: nil) }
        let suggestions = completer.suggestions.prefix(5).filter { $0.title != destination }
        if !suggestions.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(suggestions.enumerated()), id: \.offset) { _, suggestion in
                    Button {
                        city = suggestion.title
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.title).font(.subheadline.weight(.bold))
                            if !suggestion.subtitle.isEmpty {
                                Text(suggestion.subtitle).font(.caption).foregroundStyle(FootprintPalette.secondary)
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Divider().padding(.leading, 14)
                }
            }
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    @ViewBuilder
    private var howLongStep: some View {
        Text("How long?").font(.title.weight(.black))
        VStack(spacing: 12) {
            Stepper(dayCount == 1 ? "1 day" : "\(dayCount) days", value: $dayCount, in: 1...Trip.maxDays)
                .font(.body.weight(.bold))
                .accessibilityIdentifier("trip-form-days")
            Divider()
            Toggle("Set dates", isOn: $hasDates)
            if hasDates {
                DatePicker("First day", selection: $start, displayedComponents: .date)
            }
        }
        .padding(14)
        .background(.white, in: RoundedRectangle(cornerRadius: 14))
        Text("Dates can wait. With them, Daypost shows the trip on Today and compares it with your footprint.")
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
        TextField("Trip name (\(destination))", text: $title)
            .textFieldStyle(.plain)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
            .accessibilityIdentifier("trip-form-title")
    }

    @ViewBuilder
    private var wishesStep: some View {
        Text("Any preferences?").font(.title.weight(.black))
        Text("Optional. Used only when AI plans the trip.")
            .font(.footnote)
            .foregroundStyle(FootprintPalette.secondary)
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
            ForEach(Self.wishes, id: \.self) { wish in
                let on = chosen.contains(wish)
                Button {
                    if on { chosen.remove(wish) } else { chosen.insert(wish) }
                } label: {
                    Text(wish)
                        .font(.footnote.weight(.bold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(on ? .white : FootprintPalette.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(on ? FootprintPalette.night : .white, in: RoundedRectangle(cornerRadius: 14))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        TextField("Anything else, such as quiet gardens", text: $otherWish, axis: .vertical)
            .textFieldStyle(.plain)
            .lineLimit(1...3)
            .padding(14)
            .background(.white, in: RoundedRectangle(cornerRadius: 14))
        if failed {
            Text(TripLibrary.shared.errorMessage ?? "The trip was not saved.").foregroundStyle(.red)
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if step < 2 {
                Button("Next") { step += 1 }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .disabled(destination.isEmpty)
                    .accessibilityIdentifier("trip-create-next")
            } else {
                Button(hasAI ? "Plan with AI" : "Connect AI to plan") {
                    if hasAI { planning = brief } else { connectingAI = true }
                }
                .buttonStyle(FootprintPrimaryButtonStyle())
                .accessibilityIdentifier("trip-create-ai")
                Button("Plan manually") { Task { await createByHand() } }
                    .buttonStyle(TripOutlineButtonStyle())
                    .disabled(isSaving)
                    .accessibilityIdentifier("trip-create-manual")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func createByHand() async {
        isSaving = true
        defer { isSaving = false }
        let brief = brief
        let trip = Trip(
            title: brief.title, city: brief.city,
            cityCoordinate: await TripPlaceSearch.cityCenter(brief.city),
            startDate: brief.startDate, days: (0..<brief.dayCount).map { _ in TripDay() }
        )
        failed = !(await TripLibrary.shared.create(trip))
        guard !failed else { return }
        dismiss()
        onSaved(trip.id)
    }
}

/// The app's own AI setup, picking up where it was left.
struct TripConnectAISheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var setup = DiaryAISettings.shared.setupModel(startingAt: DiaryAISettings.shared.resumeStep)

    var body: some View {
        DiaryAISetupView(model: setup, offersDraft: false) { _ in dismiss() }
            .aiSheetSize()
    }
}
