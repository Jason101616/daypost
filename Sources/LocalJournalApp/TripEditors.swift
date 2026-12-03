import LocalJournalCore
import MapKit
import Observation
import SwiftUI

/// Name, destination and dates of an existing trip.
struct TripFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    var trip: Trip

    @State private var title: String
    @State private var city: String
    @State private var hasDates: Bool
    @State private var start: Date
    @State private var transport: TripLegMode?
    @State private var isSaving = false
    @State private var failed = false

    init(trip: Trip) {
        self.trip = trip
        _title = State(initialValue: trip.title)
        _city = State(initialValue: trip.city)
        _hasDates = State(initialValue: trip.startDate != nil)
        _start = State(initialValue: trip.startDate.flatMap(Self.localDate) ?? Date())
        _transport = State(initialValue: trip.defaultMode)
    }

    /// The date picker works in local time; trips keep plain dates.
    private static func localDate(_ day: String) -> Date? {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar(identifier: .gregorian)
            .date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedCity: String { city.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !(trimmedTitle.isEmpty && trimmedCity.isEmpty) && !isSaving }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Trip name", text: $title)
                    TextField("City or area", text: $city)
                } footer: {
                    Text("The city helps place searches. It is looked up on Apple Maps.")
                }
                Section {
                    Picker("Usual way between places", selection: $transport) {
                        Text("By distance").tag(TripLegMode?.none)
                        ForEach([TripLegMode.walk, .bike, .drive, .ride, .transit], id: \.self) {
                            Text($0.title).tag(TripLegMode?.some($0))
                        }
                    }
                    Toggle("Set dates", isOn: $hasDates)
                    if hasDates {
                        DatePicker("First day", selection: $start, displayedComponents: .date)
                    }
                } footer: {
                    Text("Days keep their places when the dates change. With dates, Daypost can show the trip on Today and compare it with your footprint.")
                }
                if failed {
                    Text(TripLibrary.shared.errorMessage ?? "The trip was not saved.")
                        .foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Edit trip")
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }.disabled(!canSave)
                }
            }
        }
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let name = trimmedTitle.isEmpty ? trimmedCity : trimmedTitle
        let destination = trimmedCity
        let date = hasDates ? TripCalendar.string(start, in: .current) : nil
        var center = trip.cityCoordinate
        if destination != trip.city { center = await TripPlaceSearch.cityCenter(destination) }
        let coordinate = center
        let mode = transport
        failed = !(await TripLibrary.shared.update(trip.id) {
            $0.title = name
            $0.city = destination
            $0.cityCoordinate = coordinate
            $0.startDate = date
            $0.defaultMode = mode
        })
        if !failed { dismiss() }
    }
}

// MARK: - Search

@MainActor
@Observable
final class TripSearchCompleter: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private(set) var suggestions: [MKLocalSearchCompletion] = []
    @ObservationIgnored private let completer = MKLocalSearchCompleter()

    /// With `areasOnly`, shops and stations are left out.
    init(areasOnly: Bool = false) {
        super.init()
        if areasOnly { completer.resultTypes = .address }
        completer.delegate = self
    }

    func search(_ text: String, near center: FootprintCoordinate?) {
        guard !text.isEmpty else {
            suggestions = []
            return
        }
        if let center { completer.region = TripPlaceSearch.region(around: center) }
        completer.queryFragment = text
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        suggestions = completer.results
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        suggestions = []
    }
}

/// Finds a place on Apple Maps and hands it back as a stop.
struct TripPlaceSearchView: View {
    @Environment(\.dismiss) private var dismiss
    var trip: Trip
    var title: String
    var initialQuery = ""
    var choose: (TripStop) -> Void

    @State private var query = ""
    @State private var completer = TripSearchCompleter()
    @State private var results: [TripPlaceCandidate]?
    @State private var message: String?
    @State private var isSearching = false

    private var trimmed: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Search places", text: $query)
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                        .accessibilityIdentifier("trip-search-field")
                    if !trimmed.isEmpty {
                        Button {
                            Task { await search() }
                        } label: {
                            Label("Search for “\(trimmed)”", systemImage: "magnifyingglass")
                        }
                        .accessibilityIdentifier("trip-search-run")
                    }
                    if TripNetwork.shared.isOffline {
                        Text("You’re offline. Search needs a connection; a place can still be added without a map location.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if isSearching { ProgressView() }
                    if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                }
                if let results {
                    Section("Places") {
                        ForEach(results, id: \.self) { candidate in
                            row(candidate.name, candidate.address ?? "") { add(candidate) }
                                .accessibilityIdentifier("trip-search-result")
                        }
                    }
                } else if !completer.suggestions.isEmpty {
                    Section("Suggestions") {
                        ForEach(Array(completer.suggestions.prefix(8).enumerated()), id: \.offset) { _, suggestion in
                            row(suggestion.title, suggestion.subtitle) { Task { await resolve(suggestion) } }
                        }
                    }
                }
                if !trimmed.isEmpty {
                    Section {
                        Button("Add “\(trimmed)” without a map location") {
                            choose(TripStop(name: trimmed))
                            dismiss()
                        }
                        .accessibilityIdentifier("trip-search-unmapped")
                    }
                }
            }
            .navigationTitle(title)
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onAppear {
                if query.isEmpty { query = initialQuery }
            }
            .onChange(of: query) {
                results = nil
                message = nil
                completer.search(trimmed, near: trip.cityCoordinate)
            }
        }
    }

    private func row(_ name: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.subheadline.weight(.bold))
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func search() async {
        let text = trimmed
        guard !text.isEmpty else { return }
        isSearching = true
        defer { isSearching = false }
        do {
            let found = try await TripPlaceSearch.candidates(for: text, near: trip.cityCoordinate)
            guard text == trimmed else { return }
            results = found
            message = found.isEmpty ? "Apple Maps found nothing for this." : nil
        } catch {
            message = "The search did not finish. Check the connection and try again."
        }
    }

    private func resolve(_ suggestion: MKLocalSearchCompletion) async {
        isSearching = true
        defer { isSearching = false }
        do {
            let response = try await MKLocalSearch(request: .init(completion: suggestion)).start()
            if response.mapItems.count == 1 {
                add(TripPlaceSearch.candidate(response.mapItems[0]))
            } else {
                results = response.mapItems.prefix(8).map(TripPlaceSearch.candidate)
            }
        } catch {
            message = "The search did not finish. Check the connection and try again."
        }
    }

    private func add(_ candidate: TripPlaceCandidate) {
        choose(TripStop(
            name: candidate.name, coordinate: candidate.coordinate,
            mapItemIdentifier: candidate.mapItemIdentifier, address: candidate.address,
            area: candidate.area, category: candidate.category
        ))
        dismiss()
    }
}

// MARK: - Stop

struct TripStopSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    var trip: Trip

    /// A day of the trip; -1 is To Plan.
    private static let waiting = -1

    @State private var stop: TripStop
    @State private var day: Int
    @State private var searching: Search?
    @State private var savedNote: String?
    @State private var destination: TripDestination?

    private enum Search: String, Identifiable {
        case replace, locate
        var id: String { rawValue }
    }

    init(trip: Trip, stop: TripStop) {
        self.trip = trip
        _stop = State(initialValue: stop)
        _day = State(initialValue: trip.dayIndex(ofStop: stop.id) ?? Self.waiting)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $stop.name)
                    TextField("Time, such as 09:00", text: $stop.time)
                    TextField("Notes", text: $stop.notes, axis: .vertical).lineLimit(2...6)
                    Picker("Day", selection: $day) {
                        ForEach(trip.days.indices, id: \.self) { Text(trip.dayLabel($0)).tag($0) }
                        Text("Ideas").tag(Self.waiting)
                    }
                }
                if stop.type == .transport {
                    Section("Booked journey") {
                        if let end = stop.endName { LabeledContent("To", value: end) }
                        TextField("Flight or train number", text: Binding(
                            get: { stop.reference ?? "" }, set: { stop.reference = $0.isEmpty ? nil : $0 }
                        ))
                        TextField("Arrival time", text: Binding(
                            get: { stop.endTime ?? "" }, set: { stop.endTime = $0.isEmpty ? nil : $0 }
                        ))
                    }
                }
                if stop.type == .stay {
                    Section("Stay") {
                        Stepper(
                            (stop.nights ?? 1) == 1 ? "1 night" : "\(stop.nights ?? 1) nights",
                            value: Binding(get: { stop.nights ?? 1 }, set: { stop.nights = $0 }), in: 1...60
                        )
                    }
                }
                Section {
                    if let address = stop.address { Text(address).font(.footnote) }
                    Button("Replace place") { searching = .replace }
                        .accessibilityIdentifier("trip-stop-replace")
                    if stop.coordinate == nil {
                        Button("Find on the map") { searching = .locate }
                    } else {
                        Button("Directions") {
                            destination = stop.coordinate.map { TripDestination(name: stop.name, coordinate: $0) }
                        }
                        .accessibilityIdentifier("trip-stop-directions")
                    }
                    if let source = stop.sourceURL.flatMap(URL.init(string:)) {
                        Button("Open the guide it came from") { openURL(source) }
                    }
                    Button("Save place") { savePlace() }
                        .accessibilityIdentifier("trip-stop-save-place")
                    if let savedNote { Text(savedNote).font(.footnote).foregroundStyle(.secondary) }
                }
                Section {
                    Button("Delete place", role: .destructive) {
                        let id = stop.id
                        Task { await TripLibrary.shared.update(trip.id) { $0.removeStop(id: id) } }
                        dismiss()
                    }
                    .accessibilityIdentifier("trip-stop-delete")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Place")
            .tripInlineTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(stop.name.trimmingCharacters(in: .whitespaces).isEmpty)
                        .accessibilityIdentifier("trip-stop-save")
                }
            }
            .tripDirections($destination)
            .sheet(item: $searching) { search in
                TripPlaceSearchView(
                    trip: trip, title: search == .replace ? "Replace place" : "Find on the map",
                    initialQuery: stop.name
                ) { found in
                    // Replacing takes the new place's name; locating keeps the user's.
                    if search == .replace { stop.name = found.name }
                    stop.coordinate = found.coordinate
                    stop.address = found.address
                    stop.mapItemIdentifier = found.mapItemIdentifier
                    stop.area = found.area
                    stop.category = found.category
                }
                .tripSheetSize()
            }
        }
    }

    private func save() {
        let edited = stop
        let target = day
        Task {
            await TripLibrary.shared.update(trip.id) {
                $0.replace(edited)
                if target == Self.waiting {
                    $0.moveToPlan(id: edited.id)
                } else if $0.dayIndex(ofStop: edited.id) != target {
                    $0.moveStop(id: edited.id, toDay: target)
                }
            }
        }
        dismiss()
    }

    private func savePlace() {
        var copy = stop
        copy.id = UUID().uuidString
        copy.arriveBy = nil
        let place = copy
        Task {
            let saved = await TripLibrary.shared.updateSaved { _ = $0.add([place]) }
            savedNote = saved ? "Kept in Saved places." : "The place was not saved."
        }
    }
}
