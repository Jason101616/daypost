import XCTest
@testable import LocalJournalCore

private actor AsyncLimiterProbe {
    private(set) var active = 0
    private(set) var maximumActive = 0
    private(set) var started: [String] = []

    func begin(_ label: String) {
        active += 1
        maximumActive = max(maximumActive, active)
        started.append(label)
    }

    func end() {
        active -= 1
    }
}

private actor AsyncLimiterGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

final class Phase3BoundedAsyncWorkLimiterTests: XCTestCase {
    func testConcurrencyNeverExceedsConfiguredLimit() async {
        let limiter = BoundedAsyncWorkLimiter(maximumConcurrentWork: 3)
        let probe = AsyncLimiterProbe()
        let values = await withTaskGroup(of: Int?.self, returning: [Int].self) { group in
            for index in 0..<18 {
                group.addTask {
                    await limiter.run {
                        await probe.begin("\(index)")
                        try? await Task.sleep(for: .milliseconds(15))
                        await probe.end()
                        return index
                    }
                }
            }
            var values: [Int] = []
            for await value in group {
                if let value { values.append(value) }
            }
            return values
        }
        let maximumActive = await probe.maximumActive

        XCTAssertEqual(Set(values), Set(0..<18))
        XCTAssertEqual(maximumActive, 3)
    }

    func testViewportWaiterRunsBeforeEarlierBackgroundWaiter() async {
        // Sequence on observable state rather than sleeps: on a slow CI
        // runner a fixed delay can let the background waiter take the
        // permit before the viewport waiter has even registered.
        let limiter = BoundedAsyncWorkLimiter(maximumConcurrentWork: 1)
        let probe = AsyncLimiterProbe()
        let gate = AsyncLimiterGate()
        let first = Task {
            await limiter.run {
                await probe.begin("first")
                await gate.wait()
                await probe.end()
                return "first"
            }
        }
        await waitUntil { await probe.started == ["first"] }
        let background = Task {
            await limiter.run(priority: .background) {
                await probe.begin("background")
                await probe.end()
                return "background"
            }
        }
        await waitUntil { await limiter.waiterCount == 1 }
        let viewport = Task {
            await limiter.run(priority: .viewport) {
                await probe.begin("viewport")
                await probe.end()
                return "viewport"
            }
        }
        await waitUntil { await limiter.waiterCount == 2 }
        await gate.open()

        _ = await (first.value, background.value, viewport.value)
        let started = await probe.started
        XCTAssertEqual(started, ["first", "viewport", "background"])
    }

    private func waitUntil(
        timeout: Duration = .seconds(10),
        _ condition: @Sendable () async -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !(await condition()) {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for limiter state")
                return
            }
            await Task.yield()
        }
    }

    func testCancelledWaiterNeverRunsOrConsumesTransferredPermit() async {
        let limiter = BoundedAsyncWorkLimiter(maximumConcurrentWork: 1)
        let probe = AsyncLimiterProbe()
        let holder = Task {
            await limiter.run {
                await probe.begin("holder")
                try? await Task.sleep(for: .milliseconds(100))
                await probe.end()
                return true
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        let cancelled = Task {
            await limiter.run(priority: .viewport) {
                await probe.begin("cancelled")
                await probe.end()
                return true
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        cancelled.cancel()

        let cancelledValue = await cancelled.value
        let holderValue = await holder.value
        let started = await probe.started
        XCTAssertNil(cancelledValue)
        XCTAssertEqual(holderValue, true)
        XCTAssertEqual(started, ["holder"])

        let successor = await limiter.run { 42 }
        XCTAssertEqual(successor, 42)
    }
}
