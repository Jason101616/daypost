import LocalJournalCore
import SwiftUI

/// Places kept for some day. Any of them can wait among a trip’s ideas.
struct TripSavedPlacesView: View {
    @State private var library = TripLibrary.shared
    @State private var note: String?

    var body: some View {
        List {
            if let note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            if library.saved.isEmpty {
                Text("Places you save from a guide or a trip are kept here.")
                    .foregroundStyle(.secondary)
            }
            ForEach(library.saved) { place in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(place.name).font(.subheadline.weight(.black))
                        if let address = place.address {
                            Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(library.trips) { trip in
                            Button(trip.title) { add(place, to: trip) }
                        }
                        Divider()
                        Button("Remove from Saved", systemImage: "trash", role: .destructive) { remove([place.id]) }
                    } label: {
                        Label("Add to a trip", systemImage: "plus.circle")
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityIdentifier("trip-saved-menu")
                }
            }
            .onDelete { offsets in remove(offsets.map { library.saved[$0].id }) }
        }
        .navigationTitle("Saved places")
        .tripInlineTitle()
    }

    private func add(_ place: TripStop, to trip: Trip) {
        guard !(trip.stops + trip.toPlan).contains(where: { $0.isSamePlace(as: place) }) else {
            note = "\(place.name) is already in \(trip.title)."
            return
        }
        guard trip.room > 0 else {
            note = "\(trip.title) already holds \(Trip.maxPlaces) places."
            return
        }
        // The trip gets its own copy, so removing it there leaves the saved one.
        var copy = place
        copy.id = UUID().uuidString
        let added = copy
        Task {
            if await library.update(trip.id, { _ = $0.addToPlan([added]) }) {
                note = "Added \(place.name) to Ideas in \(trip.title)."
            }
        }
    }

    private func remove(_ ids: [String]) {
        Task { await library.updateSaved { saved in ids.forEach { saved.remove(id: $0) } } }
    }
}
