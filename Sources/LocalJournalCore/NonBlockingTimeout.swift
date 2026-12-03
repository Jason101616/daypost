import Foundation

/// A latency bound for read-only resolver work whose late result can be discarded.
///
/// Canonical journal mutations must use `JournalMutationRunner` or the repository;
/// this helper intentionally cannot cancel the synchronous work after timing out.
public enum NonBlockingTimeout {
    public static func value<T: Sendable>(
        timeoutSeconds: TimeInterval,
        operation: @escaping @Sendable () -> T?
    ) async -> T? {
        await withCheckedContinuation { continuation in
            let box = NonBlockingTimeoutContinuationBox(continuation)

            DispatchQueue.global(qos: .userInitiated).async {
                box.resume(returning: operation())
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) {
                box.resume(returning: nil)
            }
        }
    }
}

/// Runs a synchronous resolver away from the caller's executor and preserves
/// its eventual result. This is user-initiated QoS because callers use it for
/// capabilities currently blocking visible content (for example a first-run
/// iCloud container mount); it still never occupies the main actor.
public enum RetainedBackgroundResolver {
    public static func value<T: Sendable>(
        operation: @escaping @Sendable () -> T?
    ) async -> T? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: operation())
            }
        }
    }
}

private final class NonBlockingTimeoutContinuationBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(returning value: T?) {
        let continuation = lock.withLock {
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        continuation?.resume(returning: value)
    }
}
