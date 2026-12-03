import LocalJournalCore
import SwiftUI

/// One stretch of a day: the ways of covering it, and a hand-off to a maps
/// app.
struct TripLegSheet: View {
    @Environment(\.dismiss) private var dismiss
    var tripID: String
    var day: Int
    var legID: String

    @State private var library = TripLibrary.shared
    @State private var destination: TripDestination?

    private static let ways: [TripLegMode] = [.walk, .bike, .drive, .transit]

    private var trip: Trip? { library.trip(tripID) }
    private var plan: TripLegPlan? { trip?.legs(ofDay: day).first { $0.id == legID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let trip, let plan {
                content(trip, plan: plan)
            } else {
                Text("This stretch is no longer in the plan.")
                Button("Close") { dismiss() }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(FootprintPalette.card.ignoresSafeArea())
        .foregroundStyle(FootprintPalette.ink)
        .preferredColorScheme(.light)
        .tripDirections($destination)
        .task(id: legID) {
            guard let plan, !plan.isBooked else { return }
            await TripRouteStore.shared.compare(plan.from, plan.to, modes: Self.ways)
        }
    }

    @ViewBuilder
    private func content(_ trip: Trip, plan: TripLegPlan) -> some View {
        let from = trip.stop(plan.fromStopID)?.name ?? ""
        let to = plan.isBooked
            ? trip.stop(plan.fromStopID)?.endName ?? "Arrival"
            : trip.stop(plan.toStopID)?.name ?? ""
        HStack {
            Text("Details").font(.title2.weight(.black))
            if !plan.isBooked { preference(trip, plan: plan) }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "checkmark").font(.body.weight(.black))
                    .frame(width: 40, height: 40)
                    .background(.white, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done")
            .accessibilityIdentifier("trip-leg-done")
        }
        VStack(alignment: .leading, spacing: 6) {
            Label(from, systemImage: "circle")
            Label(to, systemImage: "mappin.circle")
        }
        .font(.subheadline)
        .foregroundStyle(FootprintPalette.secondary)
        ScrollView {
            VStack(spacing: 10) {
                ForEach(plan.isBooked ? TripLegMode.longHaul : Self.ways, id: \.self) { mode in
                    option(mode, plan: plan)
                }
            }
        }
        HStack(spacing: 14) {
            TimelineView(.everyMinute) { context in
                VStack(spacing: 0) {
                    Text("Leave now")
                    Text(context.date.formatted(date: .omitted, time: .shortened))
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(FootprintPalette.secondary)
            }
            Button {
                destination = TripDestination(name: to, coordinate: plan.to, mode: plan.mode)
            } label: {
                Label("\(plan.mode.title) directions", systemImage: "location.fill")
            }
            .buttonStyle(FootprintPrimaryButtonStyle())
            .accessibilityIdentifier("trip-leg-directions")
        }
    }

    private func option(_ mode: TripLegMode, plan: TripLegPlan) -> some View {
        var other = plan
        other.mode = mode
        let leg = TripRouteStore.shared.leg(other, day: day)
        let isSelected = mode == plan.mode
        return Button {
            choose(mode, plan: plan)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: mode.symbol).frame(width: 26)
                Text(mode.title).font(.subheadline.weight(.bold))
                Spacer()
                Text(leg.summary).font(.footnote).monospacedDigit()
                    .foregroundStyle(FootprintPalette.secondary)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 54)
            .background(.white, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(isSelected ? FootprintPalette.night : .clear, lineWidth: 2))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trip-mode-\(mode.rawValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func preference(_ trip: Trip, plan: TripLegPlan) -> some View {
        Menu {
            Section("Usual way for this trip") {
                Button("By distance") { prefer(nil) }
                ForEach(Self.ways, id: \.self) { mode in
                    Button(mode.title) { prefer(mode) }
                }
            }
            if plan.isChosen {
                Button("Follow the usual way here") { choose(nil, plan: plan) }
            }
            Text("Under \(Int(TripLegPlan.alwaysWalk)) m is walked unless you pick otherwise.")
        } label: {
            Label("Preference", systemImage: "slider.horizontal.3")
                .font(.caption.weight(.black))
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(.white, in: Capsule())
        }
        .accessibilityIdentifier("trip-leg-preference")
    }

    private func prefer(_ mode: TripLegMode?) {
        Task { await library.update(tripID) { $0.defaultMode = mode } }
    }

    private func choose(_ mode: TripLegMode?, plan: TripLegPlan) {
        Task {
            await library.update(tripID) { trip in
                guard var stop = trip.stop(plan.toStopID) else { return }
                if plan.isBooked {
                    stop.transportMode = mode ?? stop.transportMode
                } else {
                    stop.arriveBy = mode
                }
                trip.replace(stop)
            }
        }
    }
}
