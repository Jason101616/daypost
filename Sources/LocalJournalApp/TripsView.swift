import LocalJournalCore
import Observation
import SwiftUI

/// Asks for the trips screen from elsewhere in the app.
@MainActor
@Observable
final class TripsRouter {
    static let shared = TripsRouter()
    /// Text pasted elsewhere, waiting to open the import.
    var pendingImport: String?
    /// A trip to show.
    var requestedTripID: String?
    /// The Mac's trips window.
    var isPresented = false
}

/// The Trips tab: what is planned, what is happening and what has been.
struct TripsView: View {
    @Environment(JournalAppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    var isActive: Bool
    var connectAI: () -> Void = {}

    @State private var library = TripLibrary.shared
    @State private var router = TripsRouter.shared
    @State private var network = TripNetwork.shared
    @State private var path: [String] = []
    @State private var showingNewTrip = false
    @State private var importing: ImportRequest?

    private static let savedRoute = "saved-places"

    private struct ImportRequest: Identifiable {
        let id = UUID()
        var text: String?
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    header
                    if network.isOffline {
                        TripNotice(
                            symbol: "wifi.slash", title: "You’re offline",
                            message: "Saved trips stay readable and recording carries on. Search, directions and guide import wait until you’re back online.",
                            tone: .plain, identifier: "trips-offline"
                        ) { EmptyView() }
                    }
                    if let message = library.errorMessage {
                        Text(message).font(.footnote).foregroundStyle(.red)
                    }
                    if !library.isLoaded {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
                    } else if library.trips.isEmpty {
                        emptyState
                    } else {
                        actions
                        list
                    }
                    if !library.saved.isEmpty { savedCard }
                    if library.unreadableCount > 0 {
                        Text(unreadableNote)
                            .font(.footnote)
                            .foregroundStyle(FootprintPalette.secondary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(FootprintPalette.card.ignoresSafeArea())
            .foregroundStyle(FootprintPalette.ink)
            .navigationDestination(for: String.self) { id in
                if id == Self.savedRoute {
                    TripSavedPlacesView()
                } else {
                    TripDetailView(tripID: id, connectAI: connectAI)
                }
            }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar)
            #endif
        }
        .task(id: "\(isActive)|\(model.store.rootURL.path)|\(model.canMutateJournal)|\(scenePhase == .active)") {
            guard isActive, scenePhase == .active else { return }
            await library.reload(rootURL: model.store.rootURL)
            openRequests()
        }
        .onChange(of: router.pendingImport) { openRequests() }
        .onChange(of: router.requestedTripID) { openRequests() }
        .sheet(isPresented: $showingNewTrip) {
            TripCreateView { path = [$0] }
                .environment(model)
                .tripSheetSize()
        }
        .sheet(item: $importing) { request in
            TripImportView(target: nil, initialText: request.text) { path = [$0] }
                .environment(model)
                .tripSheetSize()
        }
    }

    private func openRequests() {
        guard isActive, library.isLoaded else { return }
        if let id = router.requestedTripID {
            router.requestedTripID = nil
            path = [id]
        }
        if let text = router.pendingImport {
            router.pendingImport = nil
            importing = ImportRequest(text: text)
        }
    }

    private var unreadableNote: String {
        let count = library.unreadableCount == 1 ? "1 trip" : "\(library.unreadableCount) trips"
        return "\(count) cannot be read yet. It may still be downloading from iCloud, or come from a newer Daypost."
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("PLAN").font(.footnote.weight(.black)).foregroundStyle(TripPalette.violet)
                .accessibilityHidden(true)
            Text("Trips").font(.largeTitle.weight(.black))
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "suitcase")
                .font(.system(size: 44))
                .foregroundStyle(Trail.colors[2])
                .accessibilityHidden(true)
            Text("No trips yet").font(.title3.weight(.black))
                .accessibilityIdentifier("trips-empty")
            Text("Turn a travel guide into a day-by-day route, or add places yourself. When you travel, your footprint shows what you actually did.")
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundStyle(FootprintPalette.secondary)
            VStack(spacing: 10) {
                Button("Import a guide") { importing = ImportRequest() }
                    .buttonStyle(FootprintPrimaryButtonStyle())
                    .accessibilityIdentifier("trips-import")
                Button("New trip") { showingNewTrip = true }
                    .buttonStyle(TripOutlineButtonStyle())
                    .accessibilityIdentifier("trips-new")
            }
            .disabled(!model.canMutateJournal)
            .padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(.white, in: RoundedRectangle(cornerRadius: 22))
        .padding(.top, 40)
    }

    private var savedCard: some View {
        NavigationLink(value: Self.savedRoute) {
            HStack {
                Image(systemName: "bookmark.fill").foregroundStyle(TripPalette.violet)
                Text("Saved places").font(.subheadline.weight(.black))
                Spacer()
                Text("\(library.saved.count)").font(.subheadline.weight(.bold))
                    .foregroundStyle(FootprintPalette.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.black))
                    .foregroundStyle(Color(white: 0.7))
            }
            .padding(16)
            .background(.white, in: RoundedRectangle(cornerRadius: 18))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("trips-saved")
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button("Import a guide") { importing = ImportRequest() }
                .buttonStyle(FootprintPrimaryButtonStyle())
                .accessibilityIdentifier("trips-import")
            Button("New trip") { showingNewTrip = true }
                .buttonStyle(TripOutlineButtonStyle())
                .accessibilityIdentifier("trips-new")
        }
        .disabled(!model.canMutateJournal)
    }

    @ViewBuilder
    private var list: some View {
        let today = TripLibrary.today
        let now = library.trips.filter { if case .active = $0.status(today: today) { true } else { false } }
        let past = library.trips.filter { $0.status(today: today) == .finished }
        let planned = library.trips
            .filter { trip in !now.contains { $0.id == trip.id } && trip.status(today: today) != .finished }
            .sorted { ($0.startDate ?? "9999") < ($1.startDate ?? "9999") }
        section("Now", now)
        section("Planned", planned)
        section("Past", past)
    }

    @ViewBuilder
    private func section(_ title: String, _ trips: [Trip]) -> some View {
        if !trips.isEmpty {
            Text(title).font(.headline.weight(.black)).padding(.horizontal, 4)
            ForEach(trips) { trip in
                NavigationLink(value: trip.id) { card(trip) }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("trip-card")
            }
        }
    }

    private func card(_ trip: Trip) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(trip.title).font(.headline.weight(.black)).lineLimit(2)
                Spacer(minLength: 8)
                if let status = trip.statusLine {
                    Text(status).font(.footnote.weight(.bold)).foregroundStyle(TripPalette.violet)
                }
            }
            Text([trip.city == trip.title ? "" : trip.city, trip.dateLine]
                .filter { !$0.isEmpty }.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(FootprintPalette.secondary)
            HStack(spacing: 4) {
                ForEach(Array(trip.days.indices.prefix(10)), id: \.self) { index in
                    Capsule().fill(TripPalette.color(day: index)).frame(width: 18, height: 5)
                }
                Spacer(minLength: 8)
                Text(trip.placeLine).font(.caption.weight(.bold)).foregroundStyle(FootprintPalette.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white, in: RoundedRectangle(cornerRadius: 22))
        .contentShape(Rectangle())
    }
}

#if os(macOS)
/// The Mac's trips: the same list and detail, in a sheet from the View menu.
struct TripsPresentation: ViewModifier {
    @Environment(JournalAppModel.self) private var model
    @State private var router = TripsRouter.shared

    func body(content: Content) -> some View {
        content.sheet(isPresented: $router.isPresented) {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Done") { router.isPresented = false }
                        .keyboardShortcut(.cancelAction)
                }
                .padding(10)
                TripsView(isActive: true)
            }
            .background(FootprintPalette.card)
            .environment(model)
            .preferredColorScheme(.light)
            .frame(minWidth: 620, idealWidth: 700, minHeight: 700, idealHeight: 780)
        }
    }
}
#endif
