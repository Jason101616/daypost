import LocalJournalCore
import SwiftUI

/// The places found, all ticked, before they go anywhere.
struct TripReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: TripImportModel
    /// A trip was made or added to.
    var onSaved: (String) -> Void
    /// The places went to Saved.
    var onKept: () -> Void

    @State private var searching: TripImportModel.Item?
    @State private var isSaving = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark").font(.body.weight(.black))
                        .frame(width: 40, height: 40)
                        .background(FootprintPalette.card, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .accessibilityIdentifier("trip-review-close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sourceCard
                    Label("Places, times and bookings read by AI can be wrong. Check them before you go.", systemImage: "info.circle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color(red: 0.11, green: 0.38, blue: 0.7))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text("Places · \(model.placeCount)").font(.title3.weight(.black))
                            .accessibilityIdentifier("trip-import-found")
                        Spacer()
                        Button(model.allSelected ? "Deselect all" : "Select all") {
                            withAnimation(Motion.snap) { model.selectAll(!model.allSelected) }
                        }
                        .font(.footnote.weight(.black))
                        .tint(FootprintPalette.ink)
                        .frame(minHeight: 32)
                        .accessibilityIdentifier("trip-import-select-all")
                    }
                    Text("\(model.keptCount) of \(model.placeCount) selected")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(FootprintPalette.secondary)
                        .accessibilityIdentifier("trip-import-count")
                    ForEach(Array(model.days.enumerated()), id: \.element.id) { index, day in
                        if model.days.count > 1 {
                            Text(day.title.isEmpty ? "Day \(index + 1)" : "Day \(index + 1) · \(day.title)")
                                .font(.subheadline.weight(.black))
                                .padding(.top, 4)
                        }
                        ForEach(day.items) { item in row(item) }
                    }
                    if let error = TripLibrary.shared.errorMessage {
                        Text(error).font(.footnote).foregroundStyle(.red)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            buttons
        }
        .background(Color.white.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
        .sheet(item: $searching) { item in
            TripPlaceSearchView(trip: model.preview, title: "Replace place", initialQuery: item.place.searchQuery) { stop in
                model.use(stop, for: item.id)
            }
            .tripSheetSize()
        }
    }

    private var sourceCard: some View {
        HStack(spacing: 12) {
            Image(systemName: model.sourceSymbol)
                .font(.title3.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 48, height: 48)
                .background(Trail.gradient, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                TextField("Plan name", text: $model.title)
                    .font(.subheadline.weight(.black))
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("trip-import-title")
                Text(model.sourceLine).font(.caption).foregroundStyle(FootprintPalette.secondary).lineLimit(1)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(FootprintPalette.card, in: RoundedRectangle(cornerRadius: 16))
    }

    private func row(_ item: TripImportModel.Item) -> some View {
        HStack(spacing: 12) {
            TripPlaceTile(stop: item.stop)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.stop.title)
                    .font(.subheadline.weight(.black))
                    .foregroundStyle(item.isOn ? FootprintPalette.ink : Color(white: 0.52))
                HStack(spacing: 4) {
                    Text(item.stop.categoryTitle)
                        .font(.caption.weight(.black))
                        .foregroundStyle(Color(red: 0.62, green: 0.44, blue: 0))
                    let detail = [item.stop.scheduleLine, item.candidate?.address ?? ""]
                        .filter { !$0.isEmpty }.joined(separator: " · ")
                    if !detail.isEmpty {
                        Text("| \(detail)").font(.caption).foregroundStyle(FootprintPalette.secondary).lineLimit(1)
                    }
                }
                matchMenu(item)
            }
            Spacer(minLength: 4)
            Button {
                withAnimation(Motion.pop) { model.toggle(item.id) }
            } label: {
                Image(systemName: item.isOn ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(item.isOn ? .black : Color(white: 0.72))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(item.place.name)
            .accessibilityValue(item.isOn ? "Ticked" : "Not ticked")
            .accessibilityAddTraits(item.isOn ? .isSelected : [])
            .accessibilityIdentifier("trip-import-tick")
        }
        .sensoryFeedback(.selection, trigger: item.isOn)
    }

    private func matchMenu(_ item: TripImportModel.Item) -> some View {
        Menu {
            ForEach(Array(item.match.candidates.prefix(5).enumerated()), id: \.offset) { index, candidate in
                Button {
                    model.choose(index, for: item.id)
                } label: {
                    let text = [candidate.name, candidate.address ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
                    if item.chosen == index { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
            }
            Button("Replace place…", systemImage: "magnifyingglass") { searching = item }
            if item.candidate != nil {
                Button("Keep without a map location") { model.choose(nil, for: item.id) }
            }
        } label: {
            if let badge = item.badge {
                Text(badge)
                    .font(.caption2.weight(.black))
                    .foregroundStyle(FootprintPalette.noteText)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 24)
                    .background(FootprintPalette.noteBackground, in: RoundedRectangle(cornerRadius: 8))
            } else {
                Text("Replace")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(Color(white: 0.52))
                    .frame(minHeight: 24)
            }
        }
        .accessibilityLabel("Map match for \(item.place.name)\(item.badge.map { ", \($0)" } ?? "")")
        .accessibilityIdentifier(item.badge == nil ? "trip-import-match-menu" : "trip-import-badge")
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            if let target = model.target, !target.days.isEmpty {
                Picker("Days start on", selection: $model.startDay) {
                    ForEach(0..<min(target.days.count + 1, Trip.maxDays), id: \.self) { index in
                        Text(index < target.days.count ? target.dayLabel(index) : "A new day").tag(index)
                    }
                }
            }
            HStack(spacing: 10) {
                if model.target == nil {
                    Button("New plan") { Task { await finish(await model.save()) } }
                        .buttonStyle(TripOutlineButtonStyle())
                        .accessibilityIdentifier("trip-import-new-plan")
                    Button("Save places") { Task { await savePlaces() } }
                        .buttonStyle(TripBlackButtonStyle())
                        .accessibilityIdentifier("trip-import-save-places")
                } else {
                    Button("Add to days") { Task { await finish(await model.save()) } }
                        .buttonStyle(TripOutlineButtonStyle())
                        .accessibilityIdentifier("trip-import-days")
                    Button("Add to Ideas") { Task { await finish(await model.saveToPlan()) } }
                        .buttonStyle(TripBlackButtonStyle())
                        .accessibilityIdentifier("trip-import-pool")
                }
            }
            .disabled(model.keptCount == 0 || isSaving)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func finish(_ id: String?) async {
        guard let id else { return }
        dismiss()
        onSaved(id)
    }

    private func savePlaces() async {
        isSaving = true
        defer { isSaving = false }
        if await model.saveToSavedPlaces() {
            dismiss()
            onKept()
        }
    }
}

/// The one black button of a pair.
struct TripBlackButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.bold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(.black, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}
