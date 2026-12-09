import Foundation

/// Creation dates already read out of branch events. An event never changes
/// once written (its hash names its bytes), so each one is decoded once.
public final class JournalCreationDateCache: @unchecked Sendable {
    private let lock = NSLock()
    /// A stored nil means the event was read and proves no date.
    private var dates: [String: Date?] = [:]
    private var decoded = 0

    public init() {}

    /// How many events have had to be decoded.
    public var decodeCount: Int { lock.withLock { decoded } }

    func date(for eventHash: String, decode: () -> Date?) -> Date? {
        if let known = lock.withLock({ dates[eventHash] }) { return known }
        let value = decode()
        lock.withLock {
            dates.updateValue(value, forKey: eventHash)
            decoded += 1
        }
        return value
    }
}

/// Runs one main-actor refresh at a time. Requests that arrive while it runs
/// are folded into a single further run, and every caller returns only after a
/// run that started after its request.
@MainActor
public final class JournalCoalescedRefresh {
    private var requested = 0
    private var latest: (@MainActor () async -> Void)?
    private var running: Task<Void, Never>?

    public init() {}

    public func run(_ work: @escaping @MainActor () async -> Void) async {
        requested += 1
        latest = work
        if let running {
            await running.value
            return
        }
        let task = Task { @MainActor in
            var started = 0
            repeat {
                started = requested
                await latest?()
            } while started != requested
            latest = nil
            running = nil
        }
        running = task
        await task.value
    }
}
