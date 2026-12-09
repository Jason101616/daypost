// Written for Daypost, after OpenMinis's scheduled task screens
// (https://github.com/OpenMinis/OpenMinis, GPL-3.0, `ScheduledTaskDetailView`
// and the chat's timer pill menu): the tasks the Assistant scheduled, when
// each fires next, and Run Now, Skip Next, on/off and delete. Also the
// reminder notification that stands in for a fire the app was not open for.
import SwiftUI
import UserNotifications
import LocalJournalCore

struct AssistantScheduledView: View {
    let model: JournalAppModel
    var onOpen: () -> Void
    @State private var scheduler = AssistantHub.shared.scheduler

    var body: some View {
        List {
            Section {
                if scheduler.jobs.isEmpty {
                    Text("No scheduled tasks.").foregroundStyle(.secondary)
                        .accessibilityIdentifier("scheduled-empty")
                }
                ForEach(scheduler.jobs) { job in
                    row(job)
                }
            } footer: {
                Text("Ask the Assistant to remind you, check in, or do something later or every day. Tasks run only while Daypost is open; if it is closed when one is due, a notification reminds you instead.")
            }
        }
        .navigationTitle("Scheduled Tasks")
    }

    private func row(_ job: AssistantScheduledJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(job.title).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                Toggle("On", isOn: Binding(get: { job.isEnabled }, set: { scheduler.setEnabled(job.id, $0) }))
                    .labelsHidden()
                    .disabled(job.isFinished)
                    .accessibilityIdentifier("scheduled-toggle-\(job.title)")
            }
            Text(ScheduledTaskTool.describe(job.trigger) + " · " + (job.target == .newChat ? "new chat" : "its chat"))
                .font(.caption).foregroundStyle(.secondary)
            Text(status(job)).font(.caption2).foregroundStyle(.tertiary)
            Text(job.prompt).font(.callout).lineLimit(3)
        }
        .accessibilityIdentifier("scheduled-\(job.title)")
        .swipeActions {
            Button("Delete", systemImage: "trash", role: .destructive) { scheduler.delete(job.id) }
        }
        .contextMenu {
            if job.isEnabled && !job.isFinished {
                Button("Run Now", systemImage: "play") { Task { await scheduler.runNow(job.id) } }
                Button("Skip Next Run", systemImage: "forward") { scheduler.skipNext(job.id) }
            }
            if let chat = job.lastChatID ?? { if case .followUp(let id) = job.target { id } else { nil } }() {
                Button("Open Chat", systemImage: "bubble.left") {
                    AssistantHub.shared.resume(chat, model: model)
                    onOpen()
                }
            }
            Button("Delete", systemImage: "trash", role: .destructive) { scheduler.delete(job.id) }
        }
    }

    private func status(_ job: AssistantScheduledJob) -> String {
        var parts: [String] = []
        if job.isFinished {
            parts.append("Finished")
        } else if !job.isEnabled {
            parts.append("Off")
        } else if let next = job.nextFireAt {
            parts.append("Next " + next.formatted(.relative(presentation: .named)))
        }
        if let last = job.lastFiredAt {
            parts.append((job.lastFireOK == false ? "Last run failed " : "Last ran ") + last.formatted(.relative(presentation: .named)))
        }
        if let left = job.remaining, !job.isFinished { parts.append("\(left) left") }
        return parts.joined(separator: " · ")
    }
}

/// Upstream's insurance notification: registered when a job is armed and
/// withdrawn when the app handles the fire itself, so it only ever shows
/// when Daypost was not running. It says only that the task was due.
@MainActor
enum AssistantScheduledReminder {
    /// The latest request per job, so a withdraw that overtakes an earlier
    /// registration still wins.
    private static var generation: [String: Int] = [:]

    static func set(_ job: AssistantScheduledJob, at date: Date?) {
        let id = "assistant-job-\(job.id)"
        let title = job.title
        let mine = (generation[id] ?? 0) + 1
        generation[id] = mine
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        guard let date else {
            center.removeDeliveredNotifications(withIdentifiers: [id])
            return
        }
        Task { @MainActor in
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            guard generation[id] == mine else { return }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "Scheduled task")
            content.body = String(localized: "“\(title)” is due. Open Daypost to see whether it ran.")
            content.sound = .default
            let interval = max(1, date.addingTimeInterval(5).timeIntervalSinceNow)
            let request = UNNotificationRequest(identifier: id, content: content,
                                                trigger: UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false))
            try? await center.add(request)
        }
    }
}
