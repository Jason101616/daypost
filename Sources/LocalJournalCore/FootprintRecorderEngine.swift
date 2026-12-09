import Foundation

public enum FootprintRecordingDetail: String, Codable, Sendable, CaseIterable {
    case placesOnly
    case balanced
    case precise
}

/// The recorder's cycle, free of Core Location so it can be tested. Moving
/// asks for dense fixes. Sleeping asks for none, so the system may suspend the
/// app; an exit region, visits and significant change wake it again.
public struct FootprintRecorderEngine: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// `settling` is only read from state saved by earlier builds.
        case sleeping, moving, settling
    }

    public enum Event: Equatable, Sendable {
        /// Recording was turned on, resumed or restored after a relaunch.
        case started
        case fix(FootprintPoint)
        case exitedRegion
        case visitArrived(FootprintCoordinate)
        case visitDeparted
        /// Any opportunity to check the clock.
        case tick
    }

    public enum Action: Equatable, Sendable {
        /// Dense fixes, for a device on the move.
        case startStream
        /// At rest: no continuous fixes; the exit region, visits and
        /// significant change wake it.
        case restStream
        /// No continuous fixes at all.
        case stopStream
        case watchExit(FootprintCoordinate, radius: Double)
        case clearExit
    }

    public static let exitRadius = 150.0
    /// While moving, this far from the last anchor still counts as moving.
    static let moveStep = 40.0
    static let stillBeforeSleeping: TimeInterval = 3 * 60
    /// While resting, this far away means the device has left.
    static let leaveDistance = 70.0
    static let movingInterval: TimeInterval = 60
    static let restingInterval: TimeInterval = 5 * 60

    public private(set) var phase: Phase = .sleeping
    public private(set) var anchor: FootprintCoordinate?
    /// While moving, when the device last got anywhere.
    public private(set) var stillSince: Date?
    public var detail: FootprintRecordingDetail

    public init(detail: FootprintRecordingDetail = .balanced) {
        self.detail = detail
    }

    /// Metres between saved fixes on the move, and the accuracy needed for one
    /// to count towards that. Balanced spreads out with speed, so a fast ride
    /// costs a point every few seconds rather than every second.
    static func spacing(_ detail: FootprintRecordingDetail, speed: Double? = nil) -> (metres: Double, accuracy: Double) {
        switch detail {
        case .placesOnly: (150, 150)
        case .balanced: (min(max(25 + 3 * max(speed ?? 0, 0), 30), 120), 65)
        case .precise: (12, 40)
        }
    }

    /// How far Core Location should wait before reporting again while moving;
    /// nil asks for every fix. In 20 m steps, below the saved spacing.
    public static func distanceFilter(_ detail: FootprintRecordingDetail, speed: Double?) -> Double? {
        switch detail {
        case .placesOnly: 100
        case .balanced: max((spacing(detail, speed: speed).metres * 2 / 3 / 20).rounded(.down) * 20, 20)
        case .precise: nil
        }
    }

    /// Whether a fix is worth saving: one per spacing on the move, a few an
    /// hour at rest. The system delivers far more than a day needs.
    public func keeps(_ point: FootprintPoint, after last: FootprintPoint?) -> Bool {
        guard let last else { return true }
        let elapsed = point.time.timeIntervalSince(last.time)
        guard elapsed >= 1 else { return false }
        let distance = last.coordinate.distance(to: point.coordinate)
        let accuracy = point.horizontalAccuracy ?? 0
        if phase == .sleeping {
            return elapsed >= Self.restingInterval || distance > max(Self.leaveDistance, accuracy)
        }
        let wanted = Self.spacing(detail, speed: point.speed)
        return elapsed >= Self.movingInterval || (accuracy <= wanted.accuracy && distance >= wanted.metres)
    }

    public mutating func handle(_ event: Event, at now: Date) -> [Action] {
        if detail == .precise { return handlePrecise(event) }
        switch event {
        case .started:
            guard phase == .sleeping else {
                phase = .moving
                stillSince = now
                return [.startStream]
            }
            // With nowhere known to leave from, look for a first fix.
            guard let anchor else { return wake(now) }
            return [.restStream, .watchExit(anchor, radius: Self.exitRadius)]
        case let .fix(point):
            return handle(point, at: now)
        case .exitedRegion, .visitDeparted:
            return wake(now)
        case let .visitArrived(coordinate):
            // Visits arrive late; while moving, the clock decides instead.
            guard phase == .sleeping else { return [] }
            anchor = coordinate
            return [.watchExit(coordinate, radius: Self.exitRadius)]
        case .tick:
            return checkClock(now)
        }
    }

    private mutating func handle(_ point: FootprintPoint, at now: Date) -> [Action] {
        let accuracy = point.horizontalAccuracy ?? 0
        // A coarse fix says nothing about whether the device moved.
        guard accuracy <= 150 else { return checkClock(now) }
        let distance = anchor.map { $0.distance(to: point.coordinate) }
        if phase == .sleeping {
            guard let distance else {
                anchor = point.coordinate
                return wake(now)
            }
            guard distance > max(Self.leaveDistance, accuracy * 1.5) else { return [] }
            anchor = point.coordinate
            return wake(now)
        }
        phase = .moving
        if distance.map({ $0 >= max(Self.moveStep, accuracy * 1.5) }) ?? true {
            anchor = point.coordinate
            stillSince = point.time
        }
        return checkClock(now)
    }

    private mutating func handlePrecise(_ event: Event) -> [Action] {
        switch event {
        case .started:
            phase = .moving
            return [.clearExit, .startStream]
        case let .fix(point):
            anchor = point.coordinate
            return []
        default:
            return []
        }
    }

    private mutating func wake(_ now: Date) -> [Action] {
        guard phase != .moving else { return [] }
        phase = .moving
        stillSince = now
        return [.clearExit, .startStream]
    }

    private mutating func sleep() -> [Action] {
        phase = .sleeping
        stillSince = nil
        return [.restStream] + (anchor.map { [.watchExit($0, radius: Self.exitRadius)] } ?? [])
    }

    private mutating func checkClock(_ now: Date) -> [Action] {
        guard phase != .sleeping, let stillSince,
              now.timeIntervalSince(stillSince) >= Self.stillBeforeSleeping else { return [] }
        return sleep()
    }
}

/// What the user chose, persisted so a relaunch can restore recording.
public struct FootprintRecordingSettings: Codable, Equatable, Sendable {
    public var isOn = false
    public var detail = FootprintRecordingDetail.balanced
    public var since: Date?
    /// `.distantFuture` means until the user resumes.
    public var pausedUntil: Date?
    public var usesPhotos = true
    /// File name of the point database for the journal being recorded.
    public var databaseName: String?
    /// Minutes after midnight; nothing is recorded between them. Both nil
    /// means no quiet hours. Optional so earlier saved settings still load.
    public var quietStartMinute: Int?
    public var quietEndMinute: Int?
    public var frequentPlaces: [FootprintFrequentPlace]?

    public init() {}

    public func isPaused(at now: Date) -> Bool {
        pausedUntil.map { $0 > now } ?? false
    }

    /// Below 20% and unplugged, recording drops to Power saver.
    public func effectiveDetail(batteryLevel: Double?, isCharging: Bool) -> FootprintRecordingDetail {
        if let batteryLevel, batteryLevel >= 0, batteryLevel < 0.2, !isCharging { return .placesOnly }
        return detail
    }

    public func isQuiet(at date: Date, calendar: Calendar = .current) -> Bool {
        guard let start = quietStartMinute, let end = quietEndMinute, start != end else { return false }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start < end ? (start..<end).contains(minute) : minute >= start || minute < end
    }

    public static func untilTomorrow(from now: Date, calendar: Calendar = .current) -> Date {
        let interval = FootprintCalendar.recordInterval(
            ofDay: FootprintCalendar.recordDayString(for: now, in: calendar.timeZone), in: calendar.timeZone
        )
        return interval?.end ?? now.addingTimeInterval(86_400)
    }
}

/// A line of the on-device recording trace, for measuring battery and gaps.
public struct FootprintTraceEvent: Codable, Equatable, Sendable {
    public var time: Date
    public var event: String
    public var phase: String
    /// 0…1, nil when unknown.
    public var battery: Double?
    public var charging: Bool

    public init(time: Date, event: String, phase: String, battery: Double?, charging: Bool) {
        self.time = time
        self.event = event
        self.phase = phase
        self.battery = battery
        self.charging = charging
    }
}

public struct FootprintTraceSummary: Equatable, Sendable {
    public var events: Int
    public var longestGapWhileMoving: TimeInterval
    /// Battery points lost per hour across unplugged stretches; nil until an
    /// hour of them has been observed.
    public var batteryPercentPerHour: Double?

    public init(_ trace: [FootprintTraceEvent]) {
        events = trace.count
        var gap: TimeInterval = 0
        var drained = 0.0
        var unplugged: TimeInterval = 0
        for (a, b) in zip(trace, trace.dropFirst()) {
            let seconds = b.time.timeIntervalSince(a.time)
            if a.phase == "moving", b.phase == "moving" { gap = max(gap, seconds) }
            if !a.charging, !b.charging, let before = a.battery, let after = b.battery, after <= before {
                drained += (before - after) * 100
                unplugged += seconds
            }
        }
        longestGapWhileMoving = gap
        batteryPercentPerHour = unplugged >= 3600 ? drained / (unplugged / 3600) : nil
    }
}

/// Append-only JSON lines, trimmed so it cannot grow without bound.
public struct FootprintTraceLog: Sendable {
    public static let limit = 4_000
    public var url: URL

    public init(url: URL) {
        self.url = url
    }

    public func append(_ event: FootprintTraceEvent) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard var line = try? encoder.encode(event) else { return }
        line.append(0x0A)
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            guard let end = try? handle.seekToEnd() else { return }
            try? handle.write(contentsOf: line)
            if end > 700_000 { trim() }
        } else {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            var options: Data.WritingOptions = .atomic
            #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try? line.write(to: url, options: options)
        }
    }

    public func events() -> [FootprintTraceEvent] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return data.split(separator: 0x0A).compactMap {
            try? decoder.decode(FootprintTraceEvent.self, from: Data($0))
        }
    }

    private func trim() {
        guard let data = try? Data(contentsOf: url) else { return }
        let lines = data.split(separator: 0x0A).suffix(Self.limit / 2)
        var trimmed = Data(lines.joined(separator: [0x0A]))
        trimmed.append(0x0A)
        try? trimmed.write(to: url, options: .atomic)
    }
}
