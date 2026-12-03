import Foundation
import LocalJournalCore
import Observation

/// The trips of the open journal. Files are the truth; this is the last read.
@MainActor
@Observable
final class TripLibrary {
    static let shared = TripLibrary()

    private(set) var trips: [Trip] = []
    private(set) var unreadableCount = 0
    private(set) var saved: [TripStop] = []
    private(set) var isLoaded = false
    private(set) var errorMessage: String?
    @ObservationIgnored private var rootURL: URL?

    func trip(_ id: String) -> Trip? { trips.first { $0.id == id } }

    /// The trip happening today, if any.
    func current(today: String = TripLibrary.today) -> (trip: Trip, dayIndex: Int)? {
        for trip in trips {
            if case let .active(index) = trip.status(today: today) { return (trip, index) }
        }
        return nil
    }

    /// The logical day, so a late night still belongs to the day before.
    nonisolated static var today: String { FootprintCalendar.dayString(for: Date(), in: .current) }

    func reload(rootURL: URL) async {
        if self.rootURL != rootURL {
            self.rootURL = rootURL
            trips = []
            saved = []
            unreadableCount = 0
            isLoaded = false
        }
        let store = TripStore(rootURL: rootURL)
        let (listing, places) = await Task.detached(priority: .userInitiated) {
            #if UI_TEST_SUPPORT
            TripTestStubs.seedActiveTripIfRequested(rootURL: rootURL)
            #endif
            return (store.list(), try? store.savedPlaces().places)
        }.value
        guard self.rootURL == rootURL else { return }
        if trips != listing.trips { trips = listing.trips }
        // A list that cannot be read right now keeps what was last seen.
        if let places, saved != places { saved = places }
        unreadableCount = listing.unreadableCount
        isLoaded = true
    }

    @discardableResult
    func create(_ trip: Trip) async -> Bool {
        let saved = await mutate { try $0.create(trip) }
        if saved { Analytics.shared.log(.tripCreated) }
        return saved
    }

    @discardableResult
    func update(_ id: String, _ change: @escaping @Sendable (inout Trip) -> Void) async -> Bool {
        // Shown at once; the reload after the write settles it.
        if let index = trips.firstIndex(where: { $0.id == id }) { change(&trips[index]) }
        return await mutate { try $0.update(id, change) }
    }

    @discardableResult
    func delete(_ id: String) async -> Bool {
        trips.removeAll { $0.id == id }
        return await mutate { try $0.delete(id) }
    }

    @discardableResult
    func updateSaved(_ change: @escaping @Sendable (inout TripSavedPlaces) -> Void) async -> Bool {
        await mutate { try $0.updateSavedPlaces(change) }
    }

    func clearError() { errorMessage = nil }

    private func mutate(_ work: @escaping @Sendable (TripStore) throws -> Void) async -> Bool {
        guard let rootURL else {
            errorMessage = TripStoreError.rootUnavailable.errorDescription
            return false
        }
        let store = TripStore(rootURL: rootURL)
        var succeeded = true
        do {
            try await Task.detached(priority: .userInitiated) { try work(store) }.value
            errorMessage = nil
        } catch {
            succeeded = false
            errorMessage = "The trip was not saved. \(error.localizedDescription)"
        }
        await reload(rootURL: rootURL)
        return succeeded
    }
}
