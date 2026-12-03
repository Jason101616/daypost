import Foundation
#if os(iOS)
import UIKit
#endif

/// What costs battery, counted per day so it can be checked on a device:
/// time in each recorder state, and each job's runs and duration.
@MainActor
final class FootprintWork {
    static let shared = FootprintWork()

    struct Job: Codable, Equatable {
        var name: String
        var runs = 0
        var seconds = 0.0
        var background = 0
    }

    private struct Day: Codable {
        var date = ""
        var states: [String: Double] = [:]
        var jobs: [String: Job] = [:]
        var state: String?
        var since: Date?
    }

    private static let key = "footprint.work.v1"
    private var day: Day

    private init() {
        day = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode(Day.self, from: $0) } ?? Day()
    }

    private func roll(_ now: Date) {
        let date = now.formatted(.iso8601.year().month().day())
        guard day.date != date else { return }
        day = Day(date: date, state: day.state, since: day.state == nil ? nil : now)
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(day), forKey: Self.key)
    }

    /// The recorder moved into `state`.
    func enter(_ state: String, now: Date = Date()) {
        roll(now)
        if let previous = day.state, let since = day.since {
            day.states[previous, default: 0] += now.timeIntervalSince(since)
        }
        day.state = state
        day.since = now
        save()
    }

    func seconds(_ state: String, now: Date = Date()) -> Double {
        roll(now)
        let running = day.state == state ? day.since.map { now.timeIntervalSince($0) } ?? 0 : 0
        return (day.states[state] ?? 0) + running
    }

    var jobs: [Job] { day.jobs.values.sorted { $0.name < $1.name } }

    func measure(_ name: String, _ job: () async -> Void) async {
        let start = Date()
        #if os(iOS)
        let inBackground = UIApplication.shared.applicationState == .background
        #else
        let inBackground = false
        #endif
        await job()
        roll(Date())
        var entry = day.jobs[name] ?? Job(name: name)
        entry.runs += 1
        entry.seconds += Date().timeIntervalSince(start)
        entry.background += inBackground ? 1 : 0
        day.jobs[name] = entry
        save()
    }

    /// Whether a job that need not run now has waited long enough.
    func due(_ name: String, every: TimeInterval) -> Bool {
        let key = "footprint.work.last." + name
        let last = UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) >= every else { return false }
        UserDefaults.standard.set(Date(), forKey: key)
        return true
    }

    static var isCharging: Bool {
        #if os(iOS)
        UIDevice.current.isBatteryMonitoringEnabled = true
        return UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        #else
        return true
        #endif
    }

    static var processCPU: Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
