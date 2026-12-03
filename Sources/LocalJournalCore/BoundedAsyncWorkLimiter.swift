import Foundation

public enum AsyncWorkPriority: Int, Comparable, Sendable {
    case background = 0
    case normal = 1
    case viewport = 2

    public static func < (lhs: AsyncWorkPriority, rhs: AsyncWorkPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public actor BoundedAsyncWorkLimiter {
    public nonisolated let maximumConcurrentWork: Int

    private struct Waiter {
        var id: UUID
        var priority: AsyncWorkPriority
        var order: UInt64
        var continuation: CheckedContinuation<Bool, Never>
    }

    private var activeCount = 0
    private var nextOrder: UInt64 = 0
    private var waiters: [Waiter] = []
    private var pendingRegistrationIDs: Set<UUID> = []
    private var cancelledBeforeRegistration: Set<UUID> = []

    public init(maximumConcurrentWork: Int) {
        self.maximumConcurrentWork = max(1, maximumConcurrentWork)
    }

    /// Registered waiters, so tests can sequence work without timing sleeps.
    var waiterCount: Int { waiters.count }

    public func run<Value: Sendable>(
        priority: AsyncWorkPriority = .normal,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value? {
        guard await acquire(priority: priority) else { return nil }
        guard !Task.isCancelled else {
            release()
            return nil
        }
        let value = await operation()
        release()
        return value
    }

    private func acquire(priority: AsyncWorkPriority) async -> Bool {
        guard !Task.isCancelled else { return false }
        if activeCount < maximumConcurrentWork {
            activeCount += 1
            return true
        }

        let id = UUID()
        pendingRegistrationIDs.insert(id)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pendingRegistrationIDs.remove(id)
                if cancelledBeforeRegistration.remove(id) != nil
                    || Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                let order = nextOrder
                if nextOrder < UInt64.max {
                    nextOrder += 1
                }
                waiters.append(
                    Waiter(
                        id: id,
                        priority: priority,
                        order: order,
                        continuation: continuation
                    )
                )
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else {
            if pendingRegistrationIDs.contains(id) {
                cancelledBeforeRegistration.insert(id)
            }
            return
        }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func release() {
        precondition(activeCount > 0)
        guard !waiters.isEmpty else {
            activeCount -= 1
            return
        }
        let index = waiters.indices.min { lhs, rhs in
            let left = waiters[lhs]
            let right = waiters[rhs]
            if left.priority != right.priority {
                return left.priority > right.priority
            }
            return left.order < right.order
        }!
        let waiter = waiters.remove(at: index)
        // The released slot transfers directly to the waiter, so activeCount
        // remains unchanged.
        waiter.continuation.resume(returning: true)
    }
}
