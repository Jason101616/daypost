import XCTest
@testable import OpenMinisProviders

@MainActor
final class SchedulerTests: XCTestCase {
    private var directory: URL!
    private let chat = UUID()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("sched-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func date(_ text: String) -> Date {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: text)!
    }

    func testUpstreamTimeMaths() {
        XCTAssertEqual(AssistantScheduler.parseDuration("90s"), 90)
        XCTAssertEqual(AssistantScheduler.parseDuration("30m"), 1800)
        XCTAssertEqual(AssistantScheduler.parseDuration("2h"), 7200)
        XCTAssertEqual(AssistantScheduler.parseDuration("1d"), 86400)
        XCTAssertEqual(AssistantScheduler.parseDuration("45"), 45)
        XCTAssertNil(AssistantScheduler.parseDuration("inf"))
        XCTAssertNil(AssistantScheduler.parseDuration("1e20"))
        XCTAssertNil(AssistantScheduler.parseDuration("10w"))

        // Monday 2026-12-07 10:00: the next weekday 09:00 is Tuesday.
        let monday = date("2026-12-07 10:00")
        XCTAssertEqual(AssistantScheduler.nextCronDate(hour: 9, minute: 0, days: Set(2...6), start: nil, end: nil, from: monday),
                       date("2026-12-08 09:00"))
        XCTAssertEqual(AssistantScheduler.nextCronDate(hour: 11, minute: 30, days: [], start: nil, end: nil, from: monday),
                       date("2026-12-07 11:30"), "later today when it is still ahead")
        XCTAssertEqual(AssistantScheduler.nextCronDate(hour: 9, minute: 0, days: [7], start: nil, end: nil, from: monday),
                       date("2026-12-12 09:00"), "Saturday")
        XCTAssertNil(AssistantScheduler.nextCronDate(hour: 9, minute: 0, days: [7], start: nil, end: date("2026-12-10 00:00"), from: monday),
                     "past the end of the window")
        XCTAssertEqual(AssistantScheduler.parseDays("Mon, tue,FRIDAY"), [2, 3, 6])
        XCTAssertNil(AssistantScheduler.parseDays("mon,funday"))
    }

    func testCreateParsingMatchesTheCLI() {
        let now = date("2026-12-07 10:00")
        func plan(_ args: [String: Any]) -> Result<ScheduledTaskTool.Plan, ScheduledTaskTool.Problem> {
            ScheduledTaskTool.plan(AssistantArguments(args), conversation: chat, now: now)
        }
        XCTAssertEqual(try plan(["prompt": "Stretch", "after": "30m"]).get().trigger, .once(at: now.addingTimeInterval(1800)))
        XCTAssertEqual(try plan(["prompt": "x", "after": "30m"]).get().target, .followUp(chat), "this chat by default")
        XCTAssertEqual(try plan(["prompt": "x", "interval": "10m", "count": 3, "target": "new"]).get(),
                       .init(prompt: "x", label: nil, trigger: .loop(interval: 600, count: 3), target: .newChat))
        XCTAssertEqual(try plan(["prompt": "x", "time": "09:00", "repeat": "weekdays"]).get().trigger,
                       .cron(hour: 9, minute: 0, days: Set(2...6), start: nil, end: nil))
        XCTAssertEqual(try plan(["prompt": "x", "time": "08:15", "repeat": "once"]).get().trigger, .once(at: date("2026-12-08 08:15")))
        XCTAssertEqual(plan(["prompt": "x"]), .failure(.init(text: "Give a trigger: --after <dur> (once), --interval <dur> [--count N] (loop), or --time HH:MM [--repeat …] (cron)")))
        XCTAssertEqual(plan(["prompt": "x", "interval": "30s"]), .failure(.init(text: "--interval must be a duration of at least 60s (e.g. 10m)")))
        XCTAssertEqual(plan(["prompt": "x", "time": "25:00"]), .failure(.init(text: "--time must be HH:MM")))
        XCTAssertEqual(plan(["prompt": "x", "time": "09:00", "repeat": "custom"]), .failure(.init(text: "--days required for custom repeat (e.g. mon,tue,fri)")))
        XCTAssertEqual(plan(["after": "1m"]), .failure(.init(text: "--prompt required")))
    }

    func testRunNowDeliversAScheduledCardAndFinishesAOneShot() async throws {
        let scheduler = AssistantScheduler(directory: directory)
        var delivered: [(String, String)] = []
        var reminders: [Date?] = []
        scheduler.deliver = { job, text in delivered.append((job.id, text)); return self.chat }
        scheduler.insurance = { _, at in reminders.append(at) }

        let job = scheduler.create(prompt: "Ask how the run went", label: "Run check", trigger: .once(at: Date().addingTimeInterval(3600)), target: .followUp(chat))
        XCTAssertNotNil(scheduler.job("run check")?.nextFireAt, "armed, found by label too")
        XCTAssertNotNil(reminders.last ?? nil, "a reminder is registered")

        let ran = await scheduler.runNow(job.id)
        XCTAssertTrue(ran)
        let callback = try XCTUnwrap(AgentCallback.parse(delivered[0].1))
        XCTAssertEqual(callback.kind, .scheduled)
        XCTAssertEqual(callback.title, "Run check")
        XCTAssertEqual(callback.body, "[Scheduled task \"Run check\"]\nAsk how the run went")
        let after = try XCTUnwrap(scheduler.job(job.id))
        XCTAssertTrue(after.isFinished)
        XCTAssertNil(after.nextFireAt)
        XCTAssertEqual(after.lastChatID, chat)
        XCTAssertNil(reminders.last ?? nil, "the reminder is withdrawn")
    }

    func testLoopCountsDownAndSavedJobsComeBack() async throws {
        let scheduler = AssistantScheduler(directory: directory)
        var texts: [String] = []
        scheduler.deliver = { _, text in texts.append(text); return UUID() }
        let job = scheduler.create(prompt: "Drink water", label: nil, trigger: .loop(interval: 600, count: 3), target: .newChat)
        _ = await scheduler.runNow(job.id)
        let first = try XCTUnwrap(AgentCallback.parse(texts[0]))
        XCTAssertEqual(first.fireIndex, 1)
        XCTAssertEqual(first.remaining, 2)
        XCTAssertTrue(first.body.hasPrefix("[Scheduled task \"Drink water\" · fire 1 · remaining 2 · loop(600s×3)]\n"))
        XCTAssertNotNil(first.nextFireAt)
        XCTAssertEqual(scheduler.job(job.id)?.remaining, 2)

        scheduler.skipNext(job.id)
        XCTAssertEqual(scheduler.job(job.id)?.remaining, 1, "a skipped run counts against the count")
        scheduler.setEnabled(job.id, false)
        XCTAssertNil(scheduler.job(job.id)?.nextFireAt)

        let reopened = AssistantScheduler(directory: directory)
        XCTAssertEqual(reopened.jobs.map(\.id), [job.id])
        XCTAssertEqual(reopened.jobs.first?.remaining, 1)
        reopened.setEnabled(job.id, true)
        reopened.armAll()
        XCTAssertNotNil(reopened.job(job.id)?.nextFireAt)
        reopened.delete(job.id)
        XCTAssertTrue(AssistantScheduler(directory: directory).jobs.isEmpty)
    }

    func testToolConsentAndList() async throws {
        let scheduler = AssistantScheduler(directory: directory)
        let tool = ScheduledTaskTool(scheduler: scheduler, conversation: chat)
        XCTAssertEqual(tool.spec.effect, .outside)
        let createAsks = await tool.needsConfirmation(AssistantArguments(["action": "create"]))
        let listAsks = await tool.needsConfirmation(AssistantArguments(["action": "list"]))
        let deleteAsks = await tool.needsConfirmation(AssistantArguments(["action": "delete"]))
        XCTAssertTrue(createAsks)
        XCTAssertFalse(listAsks)
        XCTAssertFalse(deleteAsks, "stopping a task never needs asking")
        let preview = await tool.preview(AssistantArguments(["action": "create", "prompt": "Plan tomorrow", "time": "21:00", "repeat": "weekdays"]))
        XCTAssertEqual(preview?.fields.first?.value, "Weekdays at 21:00")

        let created = try await tool.run(AssistantArguments(["action": "create", "prompt": "Plan tomorrow", "time": "21:00", "label": "evening"]))
        XCTAssertFalse(created.isError)
        XCTAssertTrue(created.text.contains("\"label\":\"evening\""), created.text)
        let list = try await tool.run(AssistantArguments(["action": "list"]))
        XCTAssertTrue(list.text.contains("\"count\":1"))
        let gone = try await tool.run(AssistantArguments(["action": "delete", "id": "evening"]))
        XCTAssertFalse(gone.isError)
        let missing = try await tool.run(AssistantArguments(["action": "run", "id": "evening"]))
        XCTAssertTrue(missing.isError)
    }
}
