// Ported from OpenMinis (https://github.com/OpenMinis/OpenMinis, GPL-3.0),
// `Views/Chat/UsageStatsView.swift`'s view model: token totals per model
// from each reply's usage snapshot (input, output, cache read and creation,
// active days, chats, daily and per-chat averages, cache hit rate).
// Adapted for Daypost: the rows come from the saved chats rather than a
// SQLite usage table, and replies saved before usage was recorded are not
// counted (there is no "estimated" bucket to guess them into).
import Foundation

public struct AssistantUsageStats: Equatable, Sendable {
    public struct Model: Equatable, Sendable, Identifiable {
        public var id: String { model }
        public let model: String
        public var input = 0
        public var output = 0
        public var cacheRead = 0
        public var cacheWrite = 0
        public var days = Set<String>()
        public var chats = Set<UUID>()

        public var total: Int { input + output + cacheRead + cacheWrite }
        /// Everything the model read, cache included.
        public var allInput: Int { input + cacheRead + cacheWrite }
        public var dailyAverage: Int { total / max(days.count, 1) }
        public var perChatAverage: Int { total / max(chats.count, 1) }
        /// Upstream's hit rate: cache reads over all input, or nil with none.
        public var cacheHitRate: Double? {
            allInput > 0 && cacheRead > 0 ? Double(cacheRead) / Double(allInput) * 100 : nil
        }
    }

    /// Most used first.
    public let models: [Model]

    public var input: Int { models.reduce(0) { $0 + $1.input } }
    public var output: Int { models.reduce(0) { $0 + $1.output } }
    public var cacheRead: Int { models.reduce(0) { $0 + $1.cacheRead } }
    public var cacheWrite: Int { models.reduce(0) { $0 + $1.cacheWrite } }
    public var allInput: Int { input + cacheRead + cacheWrite }
    public var cacheHitRate: Double? { allInput > 0 && cacheRead > 0 ? Double(cacheRead) / Double(allInput) * 100 : nil }

    public init(_ conversations: [AssistantConversation], calendar: Calendar = .current) {
        var byModel: [String: Model] = [:]
        let day = DateFormatter()
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "yyyy-MM-dd"
        for conversation in conversations {
            for message in conversation.messages {
                guard let usage = message.usage, usage.total > 0 else { continue }
                var row = byModel[usage.model] ?? Model(model: usage.model)
                row.input += usage.input
                row.output += usage.output
                row.cacheRead += usage.cacheRead
                row.cacheWrite += usage.cacheWrite
                row.days.insert(day.string(from: message.createdAt))
                row.chats.insert(conversation.id)
                byModel[usage.model] = row
            }
        }
        models = byModel.values.sorted { ($0.total, $1.model) > ($1.total, $0.model) }
    }
}
