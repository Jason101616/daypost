// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Agent/Jobs/ScheduledJobRunner.swift` and the `minis-scheduled` offload
// (`NativeOffloads/ScheduledOffloadBridge.swift`): jobs that land a prompt on
// a chat once, every N minutes, or at a time of day on chosen weekdays.
// Kept unchanged: `nextCronDate`, `parseDuration`, the wall-clock
// `sleepUntil`, the fire claim, the round prefix, the time / weekday / date
// parsing and the "best effort" honesty (a timer lives only while the app
// does; a local notification is the insurance). Adapted for Daypost: jobs
// are saved and re-armed on launch (a one-shot missed while the app was
// closed fires at once); targets are this chat or a new one (no rerun,
// child-of-current or on-completion, which need the job registry); no preset
// tool call or thinking override.
import Foundation
import Observation

public enum ScheduledTrigger: Codable, Equatable, Sendable {
    case once(at: Date)
    case loop(interval: TimeInterval, count: Int?)
    /// HH:MM on `days` (Calendar weekdays, 1 = Sunday) inside [start, end].
    case cron(hour: Int, minute: Int, days: Set<Int>, start: Date?, end: Date?)

    public var logLabel: String {
        switch self {
        case .once(let at): return "once(\(AssistantScheduler.iso(at)))"
        case .loop(let interval, let count): return "loop(\(Int(interval))s×\(count.map(String.init) ?? "∞"))"
        case .cron(let h, let m, let days, _, _): return "cron(\(h):\(String(format: "%02d", m)) days=\(days.sorted()))"
        }
    }
}

public enum ScheduledTarget: Codable, Equatable, Sendable {
    case newChat
    case followUp(UUID)
}

public struct AssistantScheduledJob: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var label: String?
    public var prompt: String
    public var trigger: ScheduledTrigger
    public var target: ScheduledTarget
    public var isEnabled: Bool
    public var createdAt: Date
    public var nextFireAt: Date?
    public var firedCount: Int
    public var skippedCount: Int
    /// Fires left for a loop with a count.
    public var remaining: Int?
    public var lastFiredAt: Date?
    public var lastFireOK: Bool?
    /// The chat the last fire went to (the new chat, for a new-chat job).
    public var lastChatID: UUID?
    /// Done: a one-shot that fired, a loop that ran out, a cron past its end.
    public var isFinished: Bool

    public var title: String { label ?? String(prompt.prefix(40)) }
}

@MainActor
@Observable
public final class AssistantScheduler {
    public private(set) var jobs: [AssistantScheduledJob] = []

    /// Lands a fire's text on its chat; returns the chat, nil when it failed.
    @ObservationIgnored public var deliver: (@MainActor (AssistantScheduledJob, String) async -> UUID?)?
    /// Registers (a date) or withdraws (nil) the job's reminder notification.
    @ObservationIgnored public var insurance: (@MainActor (AssistantScheduledJob, Date?) -> Void)?

    @ObservationIgnored let directory: URL
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlight: Set<String> = []

    public static let maxJobs = 50

    public init(directory: URL) {
        self.directory = directory
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantScheduledJob].self, from: data) {
            jobs = saved
        }
    }

    private var fileURL: URL { directory.appendingPathComponent("jobs.json") }

    /// Reads the saved file again (after a backup is restored).
    public func reload() {
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([AssistantScheduledJob].self, from: data) {
            jobs = saved
        }
        armAll()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(jobs) { try? data.write(to: fileURL, options: .atomic) }
    }

    public func job(_ idOrLabel: String) -> AssistantScheduledJob? {
        jobs.first { $0.id == idOrLabel } ?? jobs.first { $0.label?.caseInsensitiveCompare(idOrLabel) == .orderedSame }
    }

    private func index(_ id: String) -> Int? { jobs.firstIndex { $0.id == id } }

    // MARK: - Create, delete, enable

    @discardableResult
    public func create(prompt: String, label: String?, trigger: ScheduledTrigger, target: ScheduledTarget, enabled: Bool = true) -> AssistantScheduledJob {
        let remaining: Int? = if case .loop(_, let count) = trigger { count } else { nil }
        let job = AssistantScheduledJob(
            id: String(UUID().uuidString.lowercased().prefix(8)), label: label, prompt: prompt, trigger: trigger,
            target: target, isEnabled: enabled, createdAt: Date(), nextFireAt: nil, firedCount: 0, skippedCount: 0,
            remaining: remaining, lastFiredAt: nil, lastFireOK: nil, lastChatID: nil, isFinished: false
        )
        jobs.append(job)
        arm(job.id)
        save()
        return jobs.last { $0.id == job.id } ?? job
    }

    public func delete(_ id: String) {
        disarm(id)
        jobs.removeAll { $0.id == id }
        save()
    }

    public func setEnabled(_ id: String, _ on: Bool) {
        guard let i = index(id) else { return }
        jobs[i].isEnabled = on
        if on { arm(id) } else { disarm(id); jobs[i].nextFireAt = nil }
        save()
    }

    /// Re-arms every saved job at launch.
    public func armAll() {
        for job in jobs where job.isEnabled && !job.isFinished { arm(job.id) }
        save()
    }

    /// Chats deleted: their follow-up jobs go with them.
    public func chatDeleted(_ chat: UUID) {
        for job in jobs where job.target == .followUp(chat) { delete(job.id) }
    }

    // MARK: - Arm

    private func disarm(_ id: String) {
        timers[id]?.cancel()
        timers[id] = nil
        if let job = jobs.first(where: { $0.id == id }) { insurance?(job, nil) }
    }

    /// The next fire of a job from `now`, nil when it has none left.
    static func nextFire(_ job: AssistantScheduledJob, now: Date, after slot: Date? = nil) -> Date? {
        guard !job.isFinished else { return nil }
        switch job.trigger {
        case .once(let at):
            return job.firedCount > 0 ? nil : at
        case .loop(let interval, _):
            if let r = job.remaining, r <= 0 { return nil }
            return (slot ?? now).addingTimeInterval(interval)
        case .cron(let hour, let minute, let days, let start, let end):
            let from = slot.map { cronSearchStart(now: now, consumedSlot: $0) } ?? now
            return nextCronDate(hour: hour, minute: minute, days: days, start: start, end: end, from: from)
        }
    }

    func arm(_ id: String, firstFireAt: Date? = nil) {
        timers[id]?.cancel()
        timers[id] = nil
        guard let i = index(id), jobs[i].isEnabled, !jobs[i].isFinished else { return }
        guard let first = firstFireAt ?? Self.nextFire(jobs[i], now: Date()) else {
            jobs[i].isFinished = true
            jobs[i].nextFireAt = nil
            return
        }
        jobs[i].nextFireAt = first
        insurance?(jobs[i], first)
        timers[id] = Task { @MainActor [weak self] in
            var next = first
            while !Task.isCancelled {
                guard await Self.sleepUntil(next), let self else { return }
                await self.fire(id, slot: next)
                guard !Task.isCancelled, let i = self.index(id) else { return }
                guard let following = Self.nextFire(self.jobs[i], now: Date(), after: next) else {
                    self.jobs[i].isFinished = true
                    self.jobs[i].nextFireAt = nil
                    self.timers[id] = nil
                    self.save()
                    return
                }
                next = following
                self.jobs[i].nextFireAt = following
                self.insurance?(self.jobs[i], following)
                self.save()
            }
        }
    }

    /// Upstream's "Skip next run": re-arm past the coming fire; a job with no
    /// later run is finished.
    public func skipNext(_ id: String) {
        guard let i = index(id), jobs[i].isEnabled, !jobs[i].isFinished, let next = jobs[i].nextFireAt else { return }
        jobs[i].skippedCount += 1
        if case .loop = jobs[i].trigger, let r = jobs[i].remaining { jobs[i].remaining = r - 1 }
        if case .once = jobs[i].trigger { jobs[i].firedCount += 1 }
        if let following = Self.nextFire(jobs[i], now: Date(), after: next) {
            arm(id, firstFireAt: following)
        } else {
            disarm(id)
            jobs[i].isFinished = true
            jobs[i].nextFireAt = nil
        }
        save()
    }

    // MARK: - Fire

    /// "Run now": one fire off-schedule; the timer keeps its own cadence.
    /// False while another fire of the job is still being handed over.
    @discardableResult
    public func runNow(_ id: String) async -> Bool {
        await fire(id, slot: nil)
    }

    @discardableResult
    private func fire(_ id: String, slot: Date?) async -> Bool {
        guard let i = index(id), Self.claim(id, in: &inFlight) else { return false }
        defer { inFlight.remove(id) }
        if let r = jobs[i].remaining, r <= 0 {
            // A loop whose last run was taken early by Run now.
            disarm(id)
            jobs[i].isFinished = true
            jobs[i].nextFireAt = nil
            save()
            return false
        }
        let job = jobs[i]
        let text = Self.envelope(job, slot: slot)
        insurance?(job, nil)
        let chat = await deliver?(job, text) ?? nil
        guard let i = index(id) else { return chat != nil }
        jobs[i].lastFiredAt = Date()
        jobs[i].lastFireOK = chat != nil
        jobs[i].lastChatID = chat ?? jobs[i].lastChatID
        jobs[i].firedCount += 1
        if let r = jobs[i].remaining { jobs[i].remaining = r - 1 }
        if jobs[i].trigger.isOnce, slot == nil {
            // Run now on a one-shot is the one-shot.
            disarm(id)
            jobs[i].isFinished = true
            jobs[i].nextFireAt = nil
        }
        save()
        return chat != nil
    }

    static func claim(_ id: String, in inFlight: inout Set<String>) -> Bool {
        inFlight.insert(id).inserted
    }

    /// The message the chat receives: upstream's `[Scheduled task …]` line
    /// and the prompt, in an `<agent_callback kind="scheduled">` envelope so
    /// it is drawn as a card, not as something the user typed.
    static func envelope(_ job: AssistantScheduledJob, slot: Date?) -> String {
        var fireIndex: Int?
        var remaining: Int?
        if !job.trigger.isOnce {
            fireIndex = job.firedCount + 1
            remaining = job.remaining.map { max(0, $0 - 1) }
        }
        var after = job
        after.firedCount += 1
        if let r = after.remaining { after.remaining = r - 1 }
        let next = job.trigger.isOnce ? nil : nextFire(after, now: Date(), after: slot ?? Date())
        return AgentCallback(
            kind: .scheduled, jobId: job.id, title: job.title, status: "running",
            body: roundPrefix(job) + job.prompt,
            fireIndex: fireIndex, remaining: remaining, triggerLabel: job.trigger.logLabel,
            nextFireAt: next.map(iso)
        ).xml
    }

    static func roundPrefix(_ job: AssistantScheduledJob) -> String {
        let name = job.title
        switch job.trigger {
        case .loop, .cron:
            let fire = job.firedCount + 1
            let remaining = job.remaining.map { " · remaining \($0 - 1 < 0 ? 0 : $0 - 1)" } ?? ""
            return "[Scheduled task \"\(name)\" · fire \(fire)\(remaining) · \(job.trigger.logLabel)]\n"
        case .once:
            return "[Scheduled task \"\(name)\"]\n"
        }
    }

    // MARK: - Upstream's time maths (unchanged)

    private static let sleepStep: TimeInterval = 30

    /// Sleeps in bounded steps against the wall clock, so a fire due while
    /// the app was suspended happens at once on resume. False when cancelled.
    static func sleepUntil(_ date: Date) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            let remaining = date.timeIntervalSinceNow
            if remaining <= 0 { return !Task.isCancelled }
            let chunk = min(remaining, sleepStep)
            do { try await Task.sleep(nanoseconds: UInt64(chunk * 1_000_000_000)) }
            catch { return false }
        }
    }

    /// Next occurrence of HH:MM on one of `days` (Calendar weekday numbers,
    /// 1 = Sunday), inside the optional [start, end] window.
    nonisolated static func nextCronDate(hour: Int, minute: Int, days: Set<Int>, start: Date?, end: Date?, from: Date) -> Date? {
        let cal = Calendar.current
        let allowed = days.isEmpty ? Set(1...7) : days
        let base = max(from, start ?? from)
        for offset in 0..<(7 * 53) {
            guard let day = cal.date(byAdding: .day, value: offset, to: cal.startOfDay(for: base)) else { continue }
            guard allowed.contains(cal.component(.weekday, from: day)) else { continue }
            var comps = cal.dateComponents([.year, .month, .day], from: day)
            comps.hour = hour; comps.minute = minute; comps.second = 0
            guard let candidate = cal.date(from: comps) else { continue }
            if candidate <= base { continue }
            if let end, candidate > end { return nil }
            return candidate
        }
        return nil
    }

    nonisolated static func cronSearchStart(now: Date, consumedSlot: Date) -> Date {
        max(now, consumedSlot).addingTimeInterval(60)
    }

    /// "30m" / "2h" / "90s" / "1d" / bare seconds.
    nonisolated public static func parseDuration(_ s: String) -> TimeInterval? {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { return nil }
        let unit = t.last!
        let numPart = "0123456789.".contains(unit) ? t : String(t.dropLast())
        guard let n = Double(numPart), n.isFinite, n >= 0 else { return nil }
        let seconds: Double
        switch unit {
        case "s": seconds = n
        case "m": seconds = n * 60
        case "h": seconds = n * 3600
        case "d": seconds = n * 86400
        default:
            guard "0123456789.".contains(unit) else { return nil }
            seconds = n
        }
        guard seconds.isFinite, seconds <= maxDurationSeconds else { return nil }
        return seconds
    }

    nonisolated static let maxDurationSeconds: TimeInterval = 10 * 365 * 86400

    nonisolated static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
    }

    nonisolated static func parseTime(_ s: String) -> (Int, Int)? {
        let parts = s.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return (h, m)
    }

    nonisolated static func parseDays(_ s: String) -> Set<Int>? {
        let map: [String: Int] = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]
        var out = Set<Int>()
        for raw in s.lowercased().split(separator: ",") {
            let key = String(raw.trimmingCharacters(in: .whitespaces).prefix(3))
            guard let d = map[key] else { return nil }
            out.insert(d)
        }
        return out
    }

    nonisolated static func parseDate(_ s: String) -> Date? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)
    }
}

extension ScheduledTrigger {
    var isOnce: Bool { if case .once = self { true } else { false } }
}
