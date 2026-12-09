// Written for Daypost. Calendar events and reminders through EventKit: read,
// and create only after the user confirms the exact item.
import Foundation
#if canImport(EventKit)
import EventKit
#endif

public struct CalendarItem: Equatable, Sendable {
    public var title: String
    public var start: Date?
    public var end: Date?
    public var allDay: Bool
    public var location: String?
    public var notes: String?
    public var calendar: String
    public var completed: Bool

    public init(title: String, start: Date?, end: Date? = nil, allDay: Bool = false, location: String? = nil,
                notes: String? = nil, calendar: String = "", completed: Bool = false) {
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.location = location
        self.notes = notes
        self.calendar = calendar
        self.completed = completed
    }
}

/// EventKit, or a fake in tests.
public protocol CalendarStore: Sendable {
    /// Asks iOS for full access the first time; false when refused.
    func requestAccess(reminders: Bool) async -> Bool
    func events(from: Date, to: Date) async throws -> [CalendarItem]
    func reminders(includeCompleted: Bool) async throws -> [CalendarItem]
    func addEvent(_ item: CalendarItem) async throws
    func addReminder(_ item: CalendarItem) async throws
}

public enum CalendarTools {
    public static func all(_ store: any CalendarStore) -> [any AssistantTool] {
        [CalendarEventsTool(store: store), RemindersListTool(store: store), CalendarCreateTool(store: store), ReminderCreateTool(store: store)]
    }

    static let denied = "Daypost has no access to Calendars or Reminders. The user can allow it in Settings › Privacy & Security."

    /// `2026-12-05`, `2026-12-05T15:00`, `2026-12-05 15:00`, full ISO 8601.
    public static func date(_ text: String?) -> (date: Date, hasTime: Bool)? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: text) { return (date, true) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for (format, hasTime) in [("yyyy-MM-dd'T'HH:mm:ss", true), ("yyyy-MM-dd'T'HH:mm", true), ("yyyy-MM-dd HH:mm", true), ("yyyy-MM-dd", false)] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return (date, hasTime) }
        }
        return nil
    }

    static func describe(_ date: Date?, allDay: Bool) -> String {
        guard let date else { return "no date" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = allDay ? "EEE yyyy-MM-dd" : "EEE yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func line(_ item: CalendarItem) -> String {
        var line = "\(describe(item.start, allDay: item.allDay))"
        if let end = item.end, !item.allDay { line += "–\(describe(end, allDay: false).suffix(5))" }
        if item.allDay { line += " (all day)" }
        line += " | \(item.title)"
        if let location = item.location, !location.isEmpty { line += " | \(location)" }
        if !item.calendar.isEmpty { line += " | \(item.calendar)" }
        if item.completed { line += " | done" }
        return line
    }
}

struct CalendarEventsTool: AssistantTool {
    let store: any CalendarStore

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "calendar_events",
            description: "List the user's calendar events between two dates (local time).",
            parameters: [
                .init("start", .string, "First day, yyyy-MM-dd.", required: true),
                .init("end", .string, "Last day, yyyy-MM-dd (inclusive, at most 92 days after start)."),
                .init("query", .string, "Only events whose title, place or notes contain this."),
            ],
            scope: .calendar, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let start = CalendarTools.date(arguments.string("start"))?.date else { return .failure("Give start as yyyy-MM-dd.") }
        let calendar = Calendar.current
        let from = calendar.startOfDay(for: start)
        let lastDay = CalendarTools.date(arguments.string("end"))?.date ?? start
        let to = min(calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: lastDay)) ?? from,
                     calendar.date(byAdding: .day, value: 92, to: from) ?? from)
        guard await store.requestAccess(reminders: false) else { return .failure(CalendarTools.denied) }
        var items = try await store.events(from: from, to: to)
        if let query = arguments.string("query")?.lowercased() {
            items = items.filter { [$0.title, $0.location ?? "", $0.notes ?? ""].joined(separator: " ").lowercased().contains(query) }
        }
        guard !items.isEmpty else { return AssistantToolOutput("No events.") }
        return AssistantToolOutput(items.prefix(200).map(CalendarTools.line).joined(separator: "\n"))
    }
}

struct RemindersListTool: AssistantTool {
    let store: any CalendarStore

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "reminders_list",
            description: "List the user's reminders (open ones unless asked otherwise).",
            parameters: [.init("include_completed", .boolean, "Also list completed reminders.")],
            scope: .calendar, effect: .read
        )
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard await store.requestAccess(reminders: true) else { return .failure(CalendarTools.denied) }
        let items = try await store.reminders(includeCompleted: arguments.bool("include_completed") ?? false)
        guard !items.isEmpty else { return AssistantToolOutput("No reminders.") }
        return AssistantToolOutput(items.prefix(200).map(CalendarTools.line).joined(separator: "\n"))
    }
}

struct CalendarCreateTool: AssistantTool {
    let store: any CalendarStore

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "calendar_create",
            description: "Add one event to the user's default calendar. The user sees it and confirms before it is added.",
            parameters: [
                .init("title", .string, "Event title.", required: true),
                .init("start", .string, "Start, yyyy-MM-dd HH:mm local time, or yyyy-MM-dd for an all-day event.", required: true),
                .init("duration_minutes", .integer, "Length in minutes (default 60)."),
                .init("location", .string, "Place."),
                .init("notes", .string, "Notes."),
            ],
            scope: .calendar, effect: .outside
        )
    }

    func item(_ arguments: AssistantArguments) -> CalendarItem? {
        guard let title = arguments.string("title"), let (start, hasTime) = CalendarTools.date(arguments.string("start")) else { return nil }
        let minutes = min(max(arguments.int("duration_minutes") ?? 60, 5), 60 * 24 * 14)
        return CalendarItem(
            title: title, start: start,
            end: hasTime ? start.addingTimeInterval(Double(minutes) * 60) : start,
            allDay: !hasTime, location: arguments.string("location"), notes: arguments.string("notes")
        )
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let item = item(arguments) else { return nil }
        var fields: [AssistantActionPreview.Field] = [.init("Title", item.title), .init("When", CalendarTools.line(item).components(separatedBy: " | ")[0])]
        if let location = item.location { fields.append(.init("Where", location)) }
        return AssistantActionPreview(verb: "Add to Calendar", fields: fields, body: item.notes)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let item = item(arguments) else { return .failure("Give a title and a start.") }
        guard await store.requestAccess(reminders: false) else { return .failure(CalendarTools.denied) }
        try await store.addEvent(item)
        return AssistantToolOutput("Added to the calendar: \(CalendarTools.line(item))")
    }
}

struct ReminderCreateTool: AssistantTool {
    let store: any CalendarStore

    var spec: AssistantToolSpec {
        AssistantToolSpec(
            name: "reminder_create",
            description: "Add one reminder to the user's default list. The user confirms before it is added.",
            parameters: [
                .init("title", .string, "What to remember.", required: true),
                .init("due", .string, "Due, yyyy-MM-dd HH:mm or yyyy-MM-dd."),
                .init("notes", .string, "Notes."),
            ],
            scope: .calendar, effect: .outside
        )
    }

    func item(_ arguments: AssistantArguments) -> CalendarItem? {
        guard let title = arguments.string("title") else { return nil }
        let due = CalendarTools.date(arguments.string("due"))
        return CalendarItem(title: title, start: due?.date, allDay: due.map { !$0.hasTime } ?? false, notes: arguments.string("notes"))
    }

    func preview(_ arguments: AssistantArguments) async -> AssistantActionPreview? {
        guard let item = item(arguments) else { return nil }
        var fields: [AssistantActionPreview.Field] = [.init("Reminder", item.title)]
        if item.start != nil { fields.append(.init("Due", CalendarTools.describe(item.start, allDay: item.allDay))) }
        return AssistantActionPreview(verb: "Add to Reminders", fields: fields, body: item.notes)
    }

    func run(_ arguments: AssistantArguments) async throws -> AssistantToolOutput {
        guard let item = item(arguments) else { return .failure("Give a title.") }
        guard await store.requestAccess(reminders: true) else { return .failure(CalendarTools.denied) }
        try await store.addReminder(item)
        return AssistantToolOutput("Added to Reminders: \(item.title)")
    }
}

// MARK: - EventKit

#if canImport(EventKit)
public final class EventKitCalendarStore: CalendarStore, @unchecked Sendable {
    private let store = EKEventStore()

    public init() {}

    public func requestAccess(reminders: Bool) async -> Bool {
        let type: EKEntityType = reminders ? .reminder : .event
        if EKEventStore.authorizationStatus(for: type) == .fullAccess { return true }
        do {
            return reminders ? try await store.requestFullAccessToReminders() : try await store.requestFullAccessToEvents()
        } catch {
            return false
        }
    }

    public func events(from: Date, to: Date) async throws -> [CalendarItem] {
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: nil)
        return store.events(matching: predicate).sorted { $0.startDate < $1.startDate }.map {
            CalendarItem(title: $0.title ?? "", start: $0.startDate, end: $0.endDate, allDay: $0.isAllDay,
                         location: $0.location, notes: $0.notes.map { String($0.prefix(500)) }, calendar: $0.calendar?.title ?? "")
        }
    }

    public func reminders(includeCompleted: Bool) async throws -> [CalendarItem] {
        let predicate = includeCompleted
            ? store.predicateForReminders(in: nil)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let found: [EKReminder] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { continuation.resume(returning: $0 ?? []) }
        }
        return found.map {
            CalendarItem(title: $0.title ?? "", start: $0.dueDateComponents?.date, allDay: $0.dueDateComponents?.hour == nil,
                         notes: $0.notes.map { String($0.prefix(500)) }, calendar: $0.calendar?.title ?? "", completed: $0.isCompleted)
        }
    }

    public func addEvent(_ item: CalendarItem) async throws {
        let event = EKEvent(eventStore: store)
        event.title = item.title
        event.startDate = item.start
        event.endDate = item.end ?? item.start
        event.isAllDay = item.allDay
        event.location = item.location
        event.notes = item.notes
        event.calendar = store.defaultCalendarForNewEvents
        try store.save(event, span: .thisEvent, commit: true)
    }

    public func addReminder(_ item: CalendarItem) async throws {
        let reminder = EKReminder(eventStore: store)
        reminder.title = item.title
        reminder.notes = item.notes
        reminder.calendar = store.defaultCalendarForNewReminders()
        if let due = item.start {
            let units: Set<Calendar.Component> = item.allDay ? [.year, .month, .day] : [.year, .month, .day, .hour, .minute]
            reminder.dueDateComponents = Calendar.current.dateComponents(units, from: due)
        }
        try store.save(reminder, commit: true)
    }
}
#endif
