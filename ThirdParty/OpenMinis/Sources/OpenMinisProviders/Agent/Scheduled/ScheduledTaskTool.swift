// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// the `minis-scheduled` CLI (`NativeOffloads/ScheduledOffloadBridge.swift`):
// the same create flags, inference of the trigger from the flags given and
// error messages, as one native tool since Daypost has no shell. Creating,
// enabling or running a job asks first; listing, stopping and deleting
// do not.
import Foundation

public struct ScheduledTaskTool: AssistantTool {
    let scheduler: AssistantScheduler
    /// The chat the tool runs in: the default target.
    let conversation: UUID

    public init(scheduler: AssistantScheduler, conversation: UUID) {
        self.scheduler = scheduler
        self.conversation = conversation
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "scheduled_task",
            description: """
            Schedule a prompt to be sent to a chat later: once (after a duration, or at HH:MM), every N minutes (loop, at least 1m, optional count), or at HH:MM daily / on weekdays / on chosen days (cron, optional start and end dates). When it fires, the prompt arrives in the chat as a scheduled-task message and you answer it then. Default target is this chat; "new" opens a new chat each time. Best effort: timers run only while Daypost is open; a notification reminds the user when a task is due. Actions: create, list, delete, enable, disable, run (fire now), skip (skip the next run). Creating, enabling and running ask the user first.
            """,
            parameters: [
                .init("action", .string, "What to do.", required: true, enumValues: ["create", "list", "delete", "enable", "disable", "run", "skip"]),
                .init("id", .string, "The task's id or label (delete, enable, disable, run, skip)."),
                .init("prompt", .string, "What to send when it fires (create)."),
                .init("label", .string, "A short name for the task."),
                .init("after", .string, "Once, after this long: 90s, 30m, 2h, 1d."),
                .init("interval", .string, "Loop: every this long, at least 1m."),
                .init("count", .integer, "Loop: how many times in all."),
                .init("time", .string, "HH:MM, 24-hour, local time: once at the next HH:MM, or the cron time."),
                .init("repeat", .string, "With time: once, daily (default), weekdays, or custom with days.", enumValues: ["once", "daily", "weekdays", "custom"]),
                .init("days", .string, "Custom repeat: mon,tue,fri …"),
                .init("start", .string, "Cron: first day, yyyy-MM-dd."),
                .init("end", .string, "Cron: last day, yyyy-MM-dd."),
                .init("target", .string, "this-chat (default) or new.", enumValues: ["this-chat", "new"]),
            ],
            scope: .none, effect: .outside
        )
    }

    public func needsConfirmation(_ arguments: AssistantArguments) async -> Bool {
        ["create", "enable", "run"].contains(arguments.string("action") ?? "")
    }

    public func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        let action = arguments.string("action") ?? ""
        switch action {
        case "create":
            guard case .success(let plan) = Self.plan(arguments, conversation: conversation) else { return nil }
            return AssistantActionPreview(
                verb: "Schedule a task",
                fields: [
                    .init("When", Self.describe(plan.trigger)),
                    .init("Where", plan.target == .newChat ? "A new chat each time" : "This chat"),
                ] + (plan.label.map { [.init("Name", $0)] } ?? []),
                body: plan.prompt
            )
        case "enable", "run":
            let job = await MainActor.run { arguments.string("id").flatMap { scheduler.job($0) } }
            guard let job else { return nil }
            return AssistantActionPreview(
                verb: action == "run" ? "Run scheduled task now" : "Turn on scheduled task",
                fields: [.init("Name", job.title), .init("When", Self.describe(job.trigger))],
                body: job.prompt
            )
        default:
            return AssistantActionPreview(verb: "Scheduled tasks", fields: [], body: action)
        }
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        let action = arguments.string("action") ?? ""
        if action == "create" {
            switch Self.plan(arguments, conversation: conversation) {
            case .failure(let message):
                return .failure(message.text)
            case .success(let plan):
                let job = await MainActor.run {
                    scheduler.create(prompt: plan.prompt, label: plan.label, trigger: plan.trigger, target: plan.target)
                }
                return AssistantToolOutput(Self.json(["created": Self.dict(job),
                    "note": "Best effort: this timer lives only while Daypost is open. A reminder notification is registered as insurance."]))
            }
        }
        if action == "list" {
            let jobs = await MainActor.run { scheduler.jobs }
            return AssistantToolOutput(Self.json(["tasks": jobs.map(Self.dict), "count": jobs.count]))
        }
        guard let key = arguments.string("id") else { return .failure("--id required for \(action)") }
        let job = await MainActor.run { scheduler.job(key) }
        guard let job else { return .failure("no task with id=\(key)") }
        switch action {
        case "delete":
            await MainActor.run { scheduler.delete(job.id) }
            return AssistantToolOutput(Self.json(["deleted": job.id]))
        case "enable", "disable":
            await MainActor.run { scheduler.setEnabled(job.id, action == "enable") }
            return AssistantToolOutput(Self.json(["id": job.id, "enabled": action == "enable"]))
        case "skip":
            await MainActor.run { scheduler.skipNext(job.id) }
            let after = await MainActor.run { scheduler.job(job.id) }
            return AssistantToolOutput(Self.json(after.map(Self.dict) ?? ["id": job.id]))
        case "run":
            let ran = await scheduler.runNow(job.id)
            return AssistantToolOutput(Self.json(["id": job.id, "ran": ran,
                "note": "Handed to the chat; it is answered there as a new turn."]))
        default:
            return .failure("action must be create|list|delete|enable|disable|run|skip")
        }
    }

    // MARK: - Upstream's create parsing

    struct Plan: Equatable {
        var prompt: String
        var label: String?
        var trigger: ScheduledTrigger
        var target: ScheduledTarget
    }

    struct Problem: Error, Equatable { var text: String }

    static func plan(_ arguments: AssistantArguments, conversation: UUID, now: Date = Date()) -> Result<Plan, Problem> {
        func str(_ k: String) -> String? {
            guard let v = arguments.string(k)?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        func fail(_ text: String) -> Result<Plan, Problem> { .failure(Problem(text: text)) }
        guard let prompt = str("prompt") else { return fail("--prompt required") }
        let target: ScheduledTarget
        switch str("target")?.lowercased() ?? "this-chat" {
        case "this-chat", "follow-up", "followup", "append": target = .followUp(conversation)
        case "new": target = .newChat
        default: return fail("--target must be this-chat|new")
        }
        let label = str("label")
        let after = str("after"), interval = str("interval"), time = str("time")
        guard after != nil || interval != nil || time != nil else {
            return fail("Give a trigger: --after <dur> (once), --interval <dur> [--count N] (loop), or --time HH:MM [--repeat …] (cron)")
        }
        if let after {
            guard let secs = AssistantScheduler.parseDuration(after), secs >= 1 else { return fail("--after must be a duration like 30m, 2h, 90s") }
            return .success(Plan(prompt: prompt, label: label, trigger: .once(at: now.addingTimeInterval(secs)), target: target))
        }
        if let interval {
            guard let secs = AssistantScheduler.parseDuration(interval), secs >= 60 else {
                return fail("--interval must be a duration of at least 60s (e.g. 10m)")
            }
            var count: Int?
            if let c = arguments.int("count") ?? str("count").flatMap({ Int($0) }) {
                guard c >= 1 else { return fail("--count must be a positive integer") }
                count = c
            }
            return .success(Plan(prompt: prompt, label: label, trigger: .loop(interval: secs, count: count), target: target))
        }
        guard let time, let (h, m) = AssistantScheduler.parseTime(time) else { return fail("--time must be HH:MM") }
        let days: Set<Int>
        switch (str("repeat") ?? "daily").lowercased() {
        case "once":
            guard let next = AssistantScheduler.nextCronDate(hour: h, minute: m, days: [], start: nil, end: nil, from: now) else {
                return fail("no future occurrence of --time \(time)")
            }
            return .success(Plan(prompt: prompt, label: label, trigger: .once(at: next), target: target))
        case "daily": days = Set(1...7)
        case "weekdays": days = Set(2...6)
        case "custom":
            guard let d = str("days"), let parsed = AssistantScheduler.parseDays(d), !parsed.isEmpty else {
                return fail("--days required for custom repeat (e.g. mon,tue,fri)")
            }
            days = parsed
        default:
            return fail("--repeat must be once|daily|weekdays|custom")
        }
        let trigger = ScheduledTrigger.cron(hour: h, minute: m, days: days,
                                            start: str("start").flatMap(AssistantScheduler.parseDate),
                                            end: str("end").flatMap(AssistantScheduler.parseDate))
        return .success(Plan(prompt: prompt, label: label, trigger: trigger, target: target))
    }

    // MARK: - Words and JSON

    /// The trigger in words, for the consent card and the settings list.
    public static func describe(_ trigger: ScheduledTrigger) -> String {
        switch trigger {
        case .once(let at):
            return "Once, " + at.formatted(date: .abbreviated, time: .shortened)
        case .loop(let interval, let count):
            let every = Duration.seconds(interval).formatted(.units(allowed: [.days, .hours, .minutes], width: .wide))
            return "Every \(every)" + (count.map { ", \($0) times" } ?? "")
        case .cron(let h, let m, let days, _, let end):
            let time = String(format: "%02d:%02d", h, m)
            let when: String
            if days.count == 7 || days.isEmpty {
                when = "Daily"
            } else if days == Set(2...6) {
                when = "Weekdays"
            } else {
                let names = Calendar.current.shortWeekdaySymbols
                when = days.sorted().map { names[$0 - 1] }.joined(separator: ", ")
            }
            return "\(when) at \(time)" + (end.map { ", until " + $0.formatted(date: .abbreviated, time: .omitted) } ?? "")
        }
    }

    static func dict(_ job: AssistantScheduledJob) -> [String: Any] {
        var d: [String: Any] = [
            "id": job.id, "title": job.title, "trigger": job.trigger.logLabel,
            "target": job.target == .newChat ? "new" : "this-chat",
            "enabled": job.isEnabled, "finished": job.isFinished, "firedCount": job.firedCount,
            "createdAt": AssistantScheduler.iso(job.createdAt), "prompt": String(job.prompt.prefix(200)),
        ]
        if let label = job.label { d["label"] = label }
        if let r = job.remaining { d["remaining"] = r }
        if let n = job.nextFireAt { d["nextFireAt"] = AssistantScheduler.iso(n) }
        if let ok = job.lastFireOK { d["lastFireOk"] = ok }
        return d
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
