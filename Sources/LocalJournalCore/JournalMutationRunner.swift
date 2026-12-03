import Foundation

private actor JournalMutationExecutionQueue {
    func perform<T: Sendable>(
        _ operation: @Sendable () throws -> T
    ) throws -> T {
        try Task.checkCancellation()
        return try operation()
    }
}

private actor JournalMutationQueueRegistry {
    private var queuesByLane: [JournalOperationLane: JournalMutationExecutionQueue] = [:]

    func queue(for lane: JournalOperationLane) -> JournalMutationExecutionQueue {
        if let existing = queuesByLane[lane] {
            return existing
        }
        let created = JournalMutationExecutionQueue()
        queuesByLane[lane] = created
        return created
    }
}

public enum JournalOperationLane: Hashable, Sendable {
    case canonicalJournal(rootKey: String)
    case searchCache
    case backup

    public static func canonicalJournal(rootURL: URL) -> JournalOperationLane {
        .canonicalJournal(
            rootKey: JournalStore.canonicalRootIdentity(for: rootURL)
        )
    }
}

public enum JournalMutationState: Equatable, Sendable {
    case running(operationID: UUID, label: String)
    case pending(operationID: UUID, label: String)
    case succeeded(operationID: UUID, label: String)
    case recoveryRequired(operationID: UUID, label: String, message: String)
    case failed(operationID: UUID, label: String, message: String)
}

public enum JournalMutationRunner {
    private static let queueRegistry = JournalMutationQueueRegistry()

    public static func run<T: Sendable>(
        operationID: UUID = UUID(),
        lane: JournalOperationLane,
        label: String,
        pendingAfter: TimeInterval,
        onState: @escaping @Sendable (JournalMutationState) async -> Void = { _ in },
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        await onState(.running(operationID: operationID, label: label))

        let pendingNotice = Task.detached(priority: .utility) {
            let clampedSeconds = max(pendingAfter, 0)
            let nanoseconds = UInt64(
                min(clampedSeconds * 1_000_000_000, Double(UInt64.max))
            )
            if nanoseconds > 0 {
                try? await Task.sleep(nanoseconds: nanoseconds)
            }
            guard !Task.isCancelled else { return }
            await onState(.pending(operationID: operationID, label: label))
        }

        do {
            let executionQueue = await queueRegistry.queue(for: lane)
            let value = try await executionQueue.perform(operation)
            pendingNotice.cancel()
            await pendingNotice.value
            await onState(.succeeded(operationID: operationID, label: label))
            return value
        } catch {
            pendingNotice.cancel()
            await pendingNotice.value
            await onState(
                .failed(
                    operationID: operationID,
                    label: label,
                    message: String(describing: error)
                )
            )
            throw error
        }
    }
}
