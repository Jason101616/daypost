import Foundation

/// CloudKit-free persistence boundary for the legacy branch graph. The event
/// values and canonical codec stay unchanged; this seam only separates the
/// repository writer from their current filesystem storage mechanism.
public protocol JournalEventStore: Sendable {
    func load() throws -> JournalEntryBranchSnapshot
    func appendBatch(
        _ events: [JournalEntryBranchEvent],
        validatedAgainst current: JournalEntryBranchSnapshot
    ) throws -> JournalEntryBranchSnapshot
    func recordProjectionComplete(
        events: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchProjectionReceipt
    /// When the stored event was last written, or nil when unknown. Used only
    /// to tell an abandoned operation from one still arriving.
    func modificationDate(of event: JournalEntryBranchEvent) -> Date?
}

public extension JournalEventStore {
    func modificationDate(of event: JournalEntryBranchEvent) -> Date? {
        _ = event
        return nil
    }

    func append(
        _ event: JournalEntryBranchEvent
    ) throws -> JournalEntryBranchAppendResult {
        let current = try load()
        let wasPresent = current.events.contains { $0.selfHash == event.selfHash }
        _ = try appendBatch([event], validatedAgainst: current)
        return wasPresent ? .alreadyPresent : .appended
    }
}

/// Legacy adapter. All bytes, validation, durability, paths, and ordering are
/// delegated to `JournalEntryBranchLog`; the adapter introduces no new codec.
public struct FileSystemJournalEventStore: JournalEventStore, Sendable {
    private let log: JournalEntryBranchLog

    public init(rootURL: URL) throws {
        log = try JournalEntryBranchLog(rootURL: rootURL)
    }

    init(branchLog: JournalEntryBranchLog) {
        log = branchLog
    }

    public func load() throws -> JournalEntryBranchSnapshot {
        try log.load()
    }

    public func appendBatch(
        _ events: [JournalEntryBranchEvent],
        validatedAgainst current: JournalEntryBranchSnapshot
    ) throws -> JournalEntryBranchSnapshot {
        try log.appendBatch(events, validatedAgainst: current)
    }

    public func recordProjectionComplete(
        events: [JournalEntryBranchEvent]
    ) throws -> JournalEntryBranchProjectionReceipt {
        try log.recordProjectionComplete(events: events)
    }

    public func modificationDate(of event: JournalEntryBranchEvent) -> Date? {
        log.modificationDate(of: event)
    }
}
