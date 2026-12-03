import Foundation

public struct JournalEditorFeatureState: Equatable, Sendable {
    public var selectedDate: Date
    public var selectedEntry: JournalEntry
    public var hasUnsavedDraft: Bool
    public var lastSavedAt: Date?

    public init(
        selectedDate: Date,
        selectedEntry: JournalEntry,
        hasUnsavedDraft: Bool = false,
        lastSavedAt: Date? = nil
    ) {
        self.selectedDate = selectedDate
        self.selectedEntry = selectedEntry
        self.hasUnsavedDraft = hasUnsavedDraft
        self.lastSavedAt = lastSavedAt
    }

    public mutating func reduce(_ action: JournalEditorFeatureAction) {
        switch action {
        case .select(let date, let entry):
            selectedDate = date
            selectedEntry = entry
        case .showEmpty(let date):
            selectedDate = date
            selectedEntry = JournalEntry(date: date)
        case .setDraftDirty(let isDirty):
            hasUnsavedDraft = isDirty
        case .markSaved(let date):
            hasUnsavedDraft = false
            lastSavedAt = date
        }
    }
}

public enum JournalEditorFeatureAction: Equatable, Sendable {
    case select(date: Date, entry: JournalEntry)
    case showEmpty(date: Date)
    case setDraftDirty(Bool)
    case markSaved(Date)
}
