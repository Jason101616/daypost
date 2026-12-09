import Foundation
import LocalJournalCore
import Observation
import os
import SwiftUI

/// Names the map cells the footprint has none for yet. It works through them in
/// the background whether or not a screen is waiting, and saves as it goes, so
/// screens draw with whatever names are known.
@MainActor
@Observable
final class FootprintRegionResolver {
    static let shared = FootprintRegionResolver()

    /// Bumped each time newly learned names have been saved.
    private(set) var revision = 0
    private(set) var isRunning = false
    @ObservationIgnored private var queue: [FootprintOverview.Unresolved] = []

    private static let batch = 8

    func resolve(_ pending: [FootprintOverview.Unresolved]) {
        queue = pending
        guard !isRunning, !queue.isEmpty else { return }
        isRunning = true
        Task(priority: .utility) { await run() }
    }

    private func run() async {
        var learned: [String: FootprintRegion] = [:]
        var failures = 0
        while let next = queue.first, failures < 3 {
            queue.removeFirst()
            if let region = await FootprintGeocoder.region(for: next.coordinate) {
                failures = 0
                learned[next.cell] = region
                // The first name shows at once, the rest a batch at a time.
                if learned.count >= (revision == 0 ? 1 : Self.batch) { await save(&learned) }
            } else {
                // Offline or throttled; the next visit tries again.
                failures += 1
            }
            // Apple throttles geocoding.
            try? await Task.sleep(for: .seconds(1.5))
        }
        await save(&learned)
        queue = []
        isRunning = false
    }

    private func save(_ learned: inout [String: FootprintRegion]) async {
        guard !learned.isEmpty else { return }
        let new = learned
        learned = [:]
        await Task.detached(priority: .utility) {
            FootprintRegionCache().add(new)
        }.value
        revision += 1
    }
}

/// The overview's pages. What was shown last time is kept in memory and on
/// disk and appears at once; the days are read and totalled off the main
/// thread and only a changed result is published.
@MainActor
@Observable
final class FootprintOverviewModel {
    private(set) var snapshot: FootprintOverviewSnapshot?

    private static var remembered: [URL: FootprintOverviewSnapshot] = [:]
    private nonisolated static let signposter = OSSignposter(subsystem: "Daypost", category: "FootprintOverview")

    func load(rootURL: URL) async {
        let cache = FootprintOverviewSnapshotCache(journalRootURL: rootURL)
        if snapshot == nil {
            if let known = Self.remembered[cache.url] {
                snapshot = known
            } else {
                let saved = await Task.detached(priority: .userInitiated) { cache.load() }.value
                if snapshot == nil { snapshot = saved }
            }
        }
        await rebuild(rootURL: rootURL)
    }

    func rebuild(rootURL: URL) async {
        let cache = FootprintOverviewSnapshotCache(journalRootURL: rootURL)
        let previous = snapshot
        let fresh = await Task.detached(priority: .userInitiated) {
            let state = Self.signposter.beginInterval("build")
            defer { Self.signposter.endInterval("build", state) }
            let days = FootprintStore(rootURL: rootURL).summaryDays()
            let fresh = FootprintOverviewSnapshot(days, regions: FootprintRegionCache().load())
            if fresh != previous { cache.save(fresh) }
            return fresh
        }.value
        guard !Task.isCancelled else { return }
        Self.remembered[cache.url] = fresh
        if fresh != snapshot { withAnimation(.smooth(duration: 0.5)) { snapshot = fresh } }
    }
}
