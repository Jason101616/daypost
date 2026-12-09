// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0):
// the `subagent_task` tool (`AIChatViewModel+ToolDefinitions.swift`) and the
// run it starts (`Agent/Jobs/HelperRunner.swift`, `AgentJobRegistry.swift`):
// a child conversation with its own tool loop and no view of the parent,
// three at a time per conversation with the rest queued, wait or background
// (the result arrives as an `<agent_callback>` message), status, steer and
// cancel, a minutes budget, the helper identity and wrap-up prompts, and
// model_choice. Adapted for Daypost: children live in memory for the life of
// the app (no resume after it is killed), get only the read tools of data the
// parent chat was already allowed to read, and there are no progress reports.
import Foundation
import Observation

@MainActor
@Observable
public final class SubAgentJob: Identifiable {
    public enum Status: String, Sendable { case queued, running, done, cancelled, timeout, failed }

    public let id: String
    public let title: String
    public let agent: String
    public let model: String
    public let task: String
    public let startedAt: Date
    public internal(set) var status: Status
    public internal(set) var finishedAt: Date?
    public internal(set) var result: String?
    public let child: AssistantChat
    @ObservationIgnored let budget: TimeInterval
    @ObservationIgnored let background: Bool
    @ObservationIgnored var waiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored var timer: Task<Void, Never>?

    init(id: String, title: String, agent: String, model: String, task: String, startedAt: Date,
         child: AssistantChat, budget: TimeInterval, background: Bool) {
        self.id = id
        self.title = title
        self.agent = agent
        self.model = model
        self.task = task
        self.startedAt = startedAt
        self.child = child
        self.budget = budget
        self.background = background
        status = .queued
    }

    public var isActive: Bool { status == .queued || status == .running }

    func elapsed(now: Date) -> String {
        let seconds = Int((finishedAt ?? now).timeIntervalSince(startedAt))
        return seconds >= 60 ? "\(seconds / 60)m\(String(format: "%02d", seconds % 60))s" : "\(seconds)s"
    }
}

@MainActor
@Observable
public final class SubAgentRunner {
    /// Upstream's `shippingChildJobsPerParent`.
    public static let maxConcurrent = 3
    public static let defaultMinutes = 10
    public static let maxMinutes = 60
    /// Rounds a sub agent gets; the last asks for the answer without tools.
    public static let childRounds = 12

    public private(set) var jobs: [SubAgentJob] = []
    @ObservationIgnored public weak var parent: AssistantChat?
    @ObservationIgnored let roster: () -> [SubAgentDefinition]
    @ObservationIgnored let helpers: () -> [OpenMinisConnection]
    @ObservationIgnored let now: () -> Date

    public init(roster: @escaping () -> [SubAgentDefinition], helpers: @escaping () -> [OpenMinisConnection] = { [] }, now: @escaping () -> Date = { Date() }) {
        self.roster = roster
        self.helpers = helpers
        self.now = now
    }

    public var activeCount: Int { jobs.filter(\.isActive).count }

    // MARK: - delegate

    func delegate(_ arguments: AssistantArguments) async -> AssistantToolOutput {
        guard let parent else { return .failure("The conversation is gone.") }
        guard let task = arguments.string("task") else { return .failure("action=delegate needs `task`: the complete brief.") }
        let agents = roster()
        guard let definition = SubAgentRoster.resolve(name: arguments.string("agent"), in: agents) else {
            return .failure("No sub agent is called \(arguments.string("agent") ?? ""). Available: \(agents.map(\.name).joined(separator: ", ")).")
        }
        let connections = Self.connections(for: definition, choice: arguments.string("model_choice"), parent: parent.routes, helpers: helpers())
        guard let first = connections.first else { return .failure("No AI connection is set up.") }
        let minutes = min(max(arguments.int("max_minutes") ?? Self.defaultMinutes, 1), Self.maxMinutes)
        var brief = task
        if let context = arguments.string("context") { brief += "\n\n--- Context from the parent agent ---\n" + context }
        let title = arguments.title.isEmpty ? String(task.prefix(60)) : arguments.title
        let child = parent.makeChild(
            connections: connections,
            identity: Self.identity(title: title, rounds: Self.childRounds, instructions: definition.instructions),
            rounds: Self.childRounds
        )
        let wait = arguments.bool("wait") ?? false
        let job = SubAgentJob(
            id: String(UUID().uuidString.lowercased().prefix(8)), title: title, agent: definition.name, model: first.model,
            task: brief, startedAt: now(), child: child, budget: TimeInterval(minutes * 60), background: !wait
        )
        jobs.append(job)
        if jobs.filter({ $0.status == .running }).count < Self.maxConcurrent { start(job) }

        guard wait else {
            return AssistantToolOutput(AssistantChat.json([
                "status": job.status.rawValue, "job_id": job.id, "agent": job.agent, "model": job.model,
                "message": job.status == .queued
                    ? "Queued: \(Self.maxConcurrent) sub agents are already running. It starts as a slot frees and its result arrives as a NEW MESSAGE (<agent_callback>). Do not re-delegate it."
                    : "The agent is running in the background. Its result will arrive as a NEW MESSAGE in this conversation (<agent_callback kind=\"finished\">) when it is done — end this turn when you have nothing else to do. Use action=status to check on it or cancel it; do not poll in a loop.",
            ]))
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if job.isActive { job.waiters.append(continuation) } else { continuation.resume() }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(job) }
        }
        return AssistantToolOutput(AssistantChat.json(report(job)), isError: job.status == .failed)
    }

    static func connections(for definition: SubAgentDefinition, choice: String?, parent: [OpenMinisConnection], helpers: [OpenMinisConnection]) -> [OpenMinisConnection] {
        if let model = definition.model, var pinned = parent.first {
            pinned.model = model
            return [pinned] + parent.filter { $0 != pinned }
        }
        switch choice?.lowercased() {
        case "sub_model": return helpers + parent.filter { !helpers.contains($0) }
        default: return parent
        }
    }

    /// Upstream's `helperIdentitySection`, for Daypost.
    static func identity(title: String, rounds: Int, instructions: String) -> String {
        var text = """
        You are running as a helper (sub-agent) inside an app called Daypost, a private journal, location footprint and trip planner on the user's device. This is the calling environment, not your identity — keep your own model identity unchanged.
        A parent agent delegated ONE focused task to you: "\(title)". You cannot see the parent conversation and it cannot see yours; everything you need is in the task text. Work the task to completion using your tools, then finish with a single clear final answer — that final message is returned verbatim to the parent agent as the result, and it is the ONLY thing the parent receives. So the final message must contain the complete deliverable itself: the full report, list or answer the task asked for, in full — never a summary of what you did or "see above". Do not ask the parent or the user questions; make reasonable assumptions and state them. Do not restate the task or add meta-commentary. You can only read: saving, creating or sending anything is left to the parent.
        You have at most \(rounds) tool rounds; on the last one tools are withdrawn and you are asked to write the deliverable from what you have, so start writing before you run out. If the task genuinely exceeds what you can do at your capability level, end your final message with a line `[ESCALATE] <one-line reason>` so the parent can rerun it on a stronger model.
        """
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { text += "\n\n--- Sub agent instructions (set by the user) ---\n" + trimmed }
        return text
    }

    private func start(_ job: SubAgentJob) {
        job.status = .running
        job.child.send(job.task)
        job.timer = Task { [weak self, weak job] in
            guard let job else { return }
            try? await Task.sleep(nanoseconds: UInt64(job.budget * 1_000_000_000))
            guard !Task.isCancelled, job.status == .running else { return }
            self?.timeOut(job)
        }
        Task { [weak self] in
            await job.child.waitUntilIdle()
            self?.finished(job)
        }
    }

    private func timeOut(_ job: SubAgentJob) {
        job.status = .timeout
        job.child.stop()
    }

    public func cancel(_ job: SubAgentJob) {
        guard job.isActive else { return }
        if job.status == .queued {
            job.status = .cancelled
            finished(job)
        } else {
            job.status = .cancelled
            job.child.stop()
        }
    }

    private func finished(_ job: SubAgentJob) {
        guard job.finishedAt == nil else { return }
        job.timer?.cancel()
        job.finishedAt = now()
        let answer = job.child.conversation.messages.last { $0.role == .assistant && !$0.text.isEmpty }?.text
        if job.status == .running {
            job.status = job.child.failure == nil && answer != nil ? .done : .failed
        }
        job.result = answer ?? job.child.failure.map { "The sub agent failed: \($0)" } ?? "The sub agent ended without a final message."
        for waiter in job.waiters { waiter.resume() }
        job.waiters = []
        if job.background, let parent {
            parent.deliver(AgentCallback(
                kind: .finished, jobId: job.id, title: job.title, status: job.status.rawValue, model: job.model,
                agent: job.agent == SubAgentDefinition.builtInName ? nil : job.agent, elapsed: job.elapsed(now: now()),
                summary: summary(job), siblings: siblings(excluding: job), body: job.result ?? ""
            ).xml)
        }
        if let next = jobs.first(where: { $0.status == .queued }) { start(next) }
    }

    private func summary(_ job: SubAgentJob) -> String {
        let calls = job.child.conversation.messages.flatMap(\.toolCalls)
        var counts: [String: Int] = [:]
        for call in calls { counts[call.name, default: 0] += 1 }
        let detail = counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let turns = job.child.conversation.messages.filter { $0.role == .assistant }.count
        return "tools \(calls.count)\(detail.isEmpty ? "" : " (\(detail))") · turns \(turns)"
    }

    private func siblings(excluding job: SubAgentJob) -> String? {
        let others = jobs.filter { $0.id != job.id && $0.isActive }
        guard !others.isEmpty else { return nil }
        let running = others.filter { $0.status == .running }.count
        let queued = others.count - running
        return "\(running) still running, \(queued) queued"
    }

    private func report(_ job: SubAgentJob) -> [String: Any] {
        var out: [String: Any] = [
            "job_id": job.id, "status": job.status.rawValue, "title": job.title, "agent": job.agent,
            "model": job.model, "elapsed": job.elapsed(now: now()),
        ]
        if let result = job.result { out["result"] = result }
        if job.status == .running, case .runningTool(let tool) = job.child.phase { out["current_tool"] = tool }
        return out
    }

    // MARK: - status / steer / cancel

    func find(_ prefix: String?) -> SubAgentJob? {
        guard let prefix = prefix?.lowercased(), !prefix.isEmpty else { return nil }
        return jobs.first { $0.id.hasPrefix(prefix) }
    }

    func handle(_ arguments: AssistantArguments) async -> AssistantToolOutput {
        switch arguments.string("action")?.lowercased() ?? "delegate" {
        case "delegate":
            return await delegate(arguments)
        case "status":
            if let id = arguments.string("job_id") {
                guard let job = find(id) else { return .failure("No sub agent with job_id \(id).") }
                return AssistantToolOutput(AssistantChat.json(report(job)))
            }
            guard !jobs.isEmpty else { return AssistantToolOutput("No sub agents in this conversation.") }
            let list = jobs.map { report($0) }
            let data = (try? JSONSerialization.data(withJSONObject: ["sub_agents": list], options: [.sortedKeys])) ?? Data()
            return AssistantToolOutput(String(decoding: data, as: UTF8.self))
        case "steer":
            guard let job = find(arguments.string("job_id")) else { return .failure("action=steer needs the job_id of a running sub agent.") }
            guard let message = arguments.string("message") else { return .failure("action=steer needs `message`.") }
            guard job.status == .running, job.child.steer(message) else {
                return .failure("Missed: \(job.id) is \(job.status.rawValue), not running.")
            }
            return AssistantToolOutput("Steer queued for \(job.id); it reads it at its next round.")
        case "cancel":
            guard let job = find(arguments.string("job_id")) else { return .failure("action=cancel needs the job_id of a sub agent.") }
            cancel(job)
            return AssistantToolOutput("Cancelled \(job.id); its partial result is posted back.")
        case "resume":
            return .failure("Daypost keeps sub agents only while the app runs; nothing to resume. Delegate the task again if it is still needed.")
        default:
            return .failure("Unknown action. Use delegate, status, steer or cancel.")
        }
    }
}

/// The `subagent_task` tool. Needs no data of its own (its child reads only
/// what this chat may), so it is never asked for.
public struct SubAgentTool: AssistantTool {
    let runner: SubAgentRunner
    let names: [String]

    @MainActor
    public init(runner: SubAgentRunner) {
        self.runner = runner
        names = runner.roster().map(\.name)
    }

    public var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: SubAgentDefinition.toolName,
            description: "Delegate a self-contained task to a sub agent — its own isolated context and tool loop, running concurrently with you — and inspect or stop the ones you started. `action` defaults to `delegate`.\n\nDELEGATE work needing many rounds of exploration (reading many days, entries, trips or pages), producing bulk output you only need a conclusion from, or splitting into independent sub-problems you can run in parallel (several calls in one turn). DO NOT delegate what you can finish in one or two tool calls, what needs the user's confirmation mid-way, or work depending on nuances of this conversation you cannot restate. A sub agent cannot see this conversation, has no memory, and can only read: write `task` as a complete brief for a capable colleague who just walked in — goal, constraints, where things are, what exactly to return. It costs a full model run, so nothing trivial. Only \(SubAgentRunner.maxConcurrent) of this conversation's sub agents run at once, but delegate everything you need anyway: extras return status=queued and start as slots free, so never re-delegate a queued task or wait for a slot.\n\nwait=false (default) returns at once with status=running and a job_id; the result arrives later as a NEW MESSAGE wrapped in <agent_callback kind=\"finished\"> (also on cancel/timeout/failure). End your turn when you have nothing else to do — never poll in a loop, never promise to report back. You do NOT need action=status to receive results.",
            parameters: [
                .init("action", .string, "\"delegate\" (default): start a sub agent on `task`. \"status\": report this conversation's sub agents — state, current tool, elapsed, model, finished results; `job_id` for one, omit for all. \"steer\": course-correct a RUNNING one without stopping it (see `message`). \"cancel\": stop the one named by `job_id`; its partial result is still posted back.", enumValues: ["delegate", "status", "steer", "cancel"]),
                .init("task", .string, "action=delegate only, required. The complete, self-contained brief: goal, success criteria, relevant dates or names, constraints, and exactly what to return. The sub agent sees nothing else."),
                .init("agent", .string, "action=delegate only. Which sub agent runs this task. Pick the one whose description matches the work; omit it to use the general one.", enumValues: names),
                .init("model_choice", .string, "action=delegate only, and only when the chosen sub agent is set to Auto. DEFAULT TO \"same_as_me\": the model the user picked for this conversation. \"sub_model\": the user's lighter helper model — only when the task is clearly mechanical and well-bounded, verifiable at a glance. \"default_model\": the user's main model.", enumValues: ["same_as_me", "default_model", "sub_model"]),
                .init("context", .string, "action=delegate only. Optional raw material to hand over verbatim (excerpts, a list of dates). Appended to the task."),
                .init("max_minutes", .integer, "action=delegate only. Wall-clock budget in minutes (default \(SubAgentRunner.defaultMinutes), maximum \(SubAgentRunner.maxMinutes)). The sub agent is stopped when it runs out and whatever it produced so far is returned with status=timeout."),
                .init("wait", .boolean, "action=delegate only. false (default): return at once with status=running; the result is posted here as a new message when done. true: block until it finishes and return the result here — only when the next step cannot proceed without it."),
                .init("job_id", .string, "action=status/steer/cancel. The job_id this tool returned (a prefix is accepted). Required for steer and cancel; omit on status to list every sub agent of this conversation."),
                .init("message", .string, "action=steer only, required. The correction, phrased as an instruction to the running sub agent. Read at its next round."),
            ],
            scope: .none, effect: .read
        )
    }

    public func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        await runner.handle(arguments)
    }
}
