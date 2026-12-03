import Foundation

public struct JournalEntryCollections: Sendable {
    public var active: [JournalEntry]
    public var trash: [JournalEntry]

    public init(active: [JournalEntry], trash: [JournalEntry]) {
        self.active = active
        self.trash = trash
    }
}

public enum JournalEntryCollectionLoader {
    public static func load(from store: JournalStore) throws -> JournalEntryCollections {
        JournalEntryCollections(
            active: try store.loadEntries(),
            trash: try store.loadTrashEntries()
        )
    }
}
