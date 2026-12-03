import LocalJournalCore
import SwiftUI

/// A shorter order for one day, shown beside the planned one before it
/// replaces anything.
struct TripOptimiseView: View {
    @Environment(\.dismiss) private var dismiss
    var trip: Trip
    var day: Int
    /// Given the plan as it was, so the change can be undone.
    var applied: (Trip) -> Void = { _ in }

    private var result: TripRouteOptimizer.Result? {
        trip.days.indices.contains(day) ? TripRouteOptimizer.optimise(trip.days[day].stops) : nil
    }

    var body: some View {
        NavigationStack {
            List {
                if let result, result.isShorter {
                    Section {
                        LabeledContent("Planned order", value: FootprintFormat.distance(result.before))
                        LabeledContent("Shorter order", value: FootprintFormat.distance(result.after))
                    } footer: {
                        Text("Straight-line distance between places. The first place, booked journeys and the night's stay do not move. Times you set are not checked.")
                    }
                    Section("New order") {
                        ForEach(Array(result.stops.enumerated()), id: \.element.id) { index, stop in
                            HStack(spacing: 10) {
                                Text("\(index + 1)").font(.caption.weight(.black)).frame(width: 22)
                                Text(stop.title).font(.subheadline.weight(.bold))
                                Spacer()
                                if !stop.time.isEmpty {
                                    Text(stop.time).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                } else if result != nil {
                    Text("Already the best route by distance.")
                        .accessibilityIdentifier("trip-optimise-best")
                } else {
                    Text("Add at least \(TripRouteOptimizer.minimumPlaces) places with a map location to optimise a day.")
                }
            }
            .navigationTitle("Optimise day \(day + 1)")
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result?.isShorter == true ? "Keep as is" : "Done") { dismiss() }
                }
                if let result, result.isShorter {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Use new order") { apply(result.stops) }
                            .accessibilityIdentifier("trip-optimise-apply")
                    }
                }
            }
        }
    }

    private func apply(_ stops: [TripStop]) {
        let order = stops.map(\.id)
        let tripID = trip.id
        let id = trip.days[day].id
        applied(trip)
        Task {
            await TripLibrary.shared.update(tripID) { trip in
                guard let index = trip.days.firstIndex(where: { $0.id == id }) else { return }
                // Anything added meanwhile keeps its place after the reordered ones.
                trip.days[index].stops.sort {
                    (order.firstIndex(of: $0.id) ?? .max) < (order.firstIndex(of: $1.id) ?? .max)
                }
            }
        }
        dismiss()
    }
}
