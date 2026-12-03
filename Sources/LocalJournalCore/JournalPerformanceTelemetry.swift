import Foundation
import OSLog

enum JournalPerformanceTelemetry {
    static let logger = Logger(
        subsystem: "com.example.daypost.LocalJournal",
        category: "performance"
    )
    static let signposter = OSSignposter(logger: logger)

    static func milliseconds(
        from started: ContinuousClock.Instant,
        to finished: ContinuousClock.Instant = .now
    ) -> Double {
        let components = started.duration(to: finished).components
        return Double(components.seconds) * 1_000
            + Double(components.attoseconds) / 1_000_000_000_000_000
    }
}
