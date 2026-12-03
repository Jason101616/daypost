import Foundation

/// Where permitted events go. The app ships `NoopAnalytics` unless it was
/// built with the `ANALYTICS` condition and an app ID.
public protocol AnalyticsProvider: Sendable {
    /// False when nothing ever leaves the device.
    var transmits: Bool { get }
    /// Called before the first send, and again after the ID is reset.
    func start(installID: UUID)
    func send(_ event: AnalyticsEvent)
    /// Stop sending and drop anything still queued.
    func stop()
}

public struct NoopAnalytics: AnalyticsProvider {
    public init() {}
    public var transmits: Bool { false }
    public func start(installID: UUID) {}
    public func send(_ event: AnalyticsEvent) {}
    public func stop() {}
}

/// The few strings analytics keeps between launches. The app supplies it;
/// Core does not choose where preferences live.
public protocol AnalyticsStorage: Sendable {
    func string(for key: String) -> String?
    /// Nil removes the key.
    func set(_ value: String?, for key: String)
}

/// One line of "See what's sent".
public struct AnalyticsRecord: Identifiable, Equatable, Sendable {
    public let id: Int
    public let date: Date
    public let event: AnalyticsEvent
}

/// The only way the app reports usage. The app owns one, `Analytics.shared`.
///
/// On unless the user turns it off. Turning it off stops the provider and
/// deletes the install ID.
public final class Analytics: @unchecked Sendable {
    public static let recentLimit = 200

    private enum Key {
        static let off = "analytics.off"
        static let installID = "analytics.installID"
        static let firstOpen = "analytics.firstOpen"
        static let once = "analytics.once."
    }

    private let lock = NSLock()
    private let storage: any AnalyticsStorage
    private let now: @Sendable () -> Date
    private var provider: any AnalyticsProvider
    private var startedID: UUID?
    private var records: [AnalyticsRecord] = []
    private var nextRecord = 0
    /// Events waiting for the user to have seen the disclosure.
    private var held: [AnalyticsEvent]?
    private var sessionStart: Date?
    private var sessionEvents: Set<AnalyticsEvent> = []
    private var lastTab: AnalyticsTab?

    public init(
        storage: any AnalyticsStorage,
        provider: any AnalyticsProvider = NoopAnalytics(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storage = storage
        self.provider = provider
        self.now = now
    }

    public func install(_ provider: any AnalyticsProvider) {
        lock.withLock {
            self.provider.stop()
            self.provider = provider
            startedID = nil
        }
    }

    // MARK: Consent

    /// The user's switch. On until they turn it off.
    public var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set {
            lock.withLock {
                storage.set(newValue ? nil : "1", for: Key.off)
                guard !newValue else { return }
                provider.stop()
                startedID = nil
                storage.set(nil, for: Key.installID)
                if held != nil { held = [] }
            }
        }
    }

    public func allows(_ level: AnalyticsConsentLevel) -> Bool {
        lock.withLock { permits(level) }
    }

    private var enabled: Bool { storage.string(for: Key.off) == nil }

    private func permits(_ level: AnalyticsConsentLevel) -> Bool {
        // Local events never leave; personalisation and ads have no grant.
        level == .analytics && enabled
    }

    /// Keeps events on the device until `releaseHold()`, so that nothing is
    /// sent before a new user has seen the disclosure and its switch.
    public func holdUntilDisclosure() {
        lock.withLock { if held == nil { held = [] } }
    }

    /// Sends what was held, if the switch is still on.
    public func releaseHold() {
        lock.withLock {
            let waiting = held ?? []
            held = nil
            for event in waiting { deliver(event) }
        }
    }

    // MARK: Identity

    /// A random ID for this install, or nil before the first send and while
    /// the switch is off. Not the IDFA or IDFV.
    public var installID: UUID? {
        lock.withLock { storedID }
    }

    /// Whether this build can send at all.
    public var transmits: Bool { lock.withLock { provider.transmits } }

    public func resetInstallID() {
        lock.withLock {
            provider.stop()
            startedID = nil
            storage.set(nil, for: Key.installID)
            if enabled { _ = ensureID() }
        }
    }

    private var storedID: UUID? {
        storage.string(for: Key.installID).flatMap(UUID.init(uuidString:))
    }

    private func ensureID() -> UUID {
        if let storedID { return storedID }
        let id = UUID()
        storage.set(id.uuidString, for: Key.installID)
        return id
    }

    // MARK: Logging

    public func log(_ event: AnalyticsEvent) {
        lock.withLock { accept(event) }
    }

    /// At most once between two app opens.
    public func logOncePerSession(_ event: AnalyticsEvent) {
        lock.withLock {
            guard permits(event.consentLevel), sessionEvents.insert(event).inserted else { return }
            accept(event)
        }
    }

    /// At most once for this install.
    public func logOnce(_ event: AnalyticsEvent) {
        lock.withLock {
            let key = Key.once + event.name
            guard permits(event.consentLevel), storage.string(for: key) == nil else { return }
            storage.set("1", for: key)
            accept(event)
        }
    }

    /// Reports a tab only when it changes.
    public func tabViewed(_ tab: AnalyticsTab) {
        lock.withLock {
            guard tab != lastTab else { return }
            lastTab = tab
            accept(.tabViewed(tab: tab))
        }
    }

    /// What iOS says about a permission. Reports only an answer that follows
    /// an unanswered state seen earlier, or a later change of answer; a state
    /// that was already settled when first seen is only remembered.
    public func permission(_ kind: AnalyticsPermission, _ result: AnalyticsPermissionResult?) {
        lock.withLock {
            let key = "analytics.permission." + kind.rawValue
            let previous = storage.string(for: key)
            let current = result?.rawValue ?? ""
            guard previous != current else { return }
            storage.set(current, for: key)
            guard previous != nil, let result else { return }
            accept(.permissionResult(kind: kind, result: result))
        }
    }

    // MARK: Sessions

    public func sessionBegan() {
        lock.withLock {
            guard sessionStart == nil else { return }
            let date = now()
            sessionStart = date
            sessionEvents = []
            let first = storage.string(for: Key.firstOpen).flatMap(TimeInterval.init)
                .map(Date.init(timeIntervalSince1970:)) ?? date
            storage.set(String(first.timeIntervalSince1970), for: Key.firstOpen)
            let days = Calendar.current.dateComponents(
                [.day],
                from: Calendar.current.startOfDay(for: first),
                to: Calendar.current.startOfDay(for: date)
            ).day ?? 0
            accept(.appOpened(dayIndex: AnalyticsDayBucket(days: days)))
        }
    }

    public func sessionEnded() {
        lock.withLock {
            guard let start = sessionStart else { return }
            sessionStart = nil
            lastTab = nil
            accept(.sessionEnded(length: AnalyticsSessionBucket(seconds: now().timeIntervalSince(start))))
        }
    }

    // MARK: Delivery

    /// The last events handed to the provider, newest last. Memory only.
    public var recent: [AnalyticsRecord] { lock.withLock { records } }

    private func accept(_ event: AnalyticsEvent) {
        guard permits(event.consentLevel) else { return }
        if held != nil {
            if held!.count < Self.recentLimit { held!.append(event) }
        } else {
            deliver(event)
        }
    }

    private func deliver(_ event: AnalyticsEvent) {
        guard permits(event.consentLevel) else { return }
        if provider.transmits {
            let id = ensureID()
            if startedID != id {
                provider.start(installID: id)
                startedID = id
            }
        }
        provider.send(event)
        records.append(AnalyticsRecord(id: nextRecord, date: now(), event: event))
        nextRecord += 1
        if records.count > Self.recentLimit { records.removeFirst(records.count - Self.recentLimit) }
    }
}
