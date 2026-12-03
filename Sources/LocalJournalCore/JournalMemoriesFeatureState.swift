import Foundation

public struct JournalMemoriesFeatureState: Equatable, Sendable {
    public var isPresented: Bool
    public var anchorDate: Date
    public var selectedEntryID: String?

    public init(
        isPresented: Bool = false,
        anchorDate: Date,
        selectedEntryID: String? = nil
    ) {
        self.isPresented = isPresented
        self.anchorDate = anchorDate
        self.selectedEntryID = selectedEntryID
    }

    public mutating func reduce(_ action: JournalMemoriesFeatureAction) {
        switch action {
        case .show(let anchorDate):
            isPresented = true
            self.anchorDate = anchorDate
            selectedEntryID = nil
        case .select(let entryID, let anchorDate):
            isPresented = true
            self.anchorDate = anchorDate
            selectedEntryID = entryID
        case .hide:
            isPresented = false
            selectedEntryID = nil
        }
    }
}

public enum JournalMemoriesFeatureAction: Equatable, Sendable {
    case show(anchorDate: Date)
    case select(entryID: String, anchorDate: Date)
    case hide
}
