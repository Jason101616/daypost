import XCTest
@testable import LocalJournalCore

private actor FakeMediaHydrator: MediaOriginalHydrating {
    private let delay: Duration
    private let results: [String: MediaAvailabilityResult]
    private(set) var maximumObservedConcurrency = 0
    private var activeCount = 0

    init(
        delay: Duration,
        results: [String: MediaAvailabilityResult]
    ) {
        self.delay = delay
        self.results = results
    }

    func hydrateOriginal(
        for ref: MediaRef,
        progress: (@Sendable (Double) -> Void)?
    ) async -> MediaAvailabilityResult {
        activeCount += 1
        maximumObservedConcurrency = max(maximumObservedConcurrency, activeCount)
        defer { activeCount -= 1 }
        progress?(0.25)
        try? await Task.sleep(for: delay)
        progress?(0.75)
        return results[ref.stableKey]
            ?? MediaAvailabilityResult(status: .localOriginal, progress: 1)
    }
}

private final class HydrationProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []

    func append(_ value: Double) {
        lock.withLock { values.append(value) }
    }

    var snapshot: [Double] {
        lock.withLock { values }
    }
}

final class Phase3MediaHydrationCoordinatorTests: XCTestCase {
    func testHydrationIsBoundedAndEveryCandidateReachesTerminalState() async {
        let refs = makeRefs(count: 12)
        let results = Dictionary(uniqueKeysWithValues: refs.enumerated().map { index, ref in
            let status: MediaAvailabilityStatus = switch index % 3 {
            case 0: .localOriginal
            case 1: .lowRes
            default: .unavailable
            }
            return (ref.stableKey, MediaAvailabilityResult(status: status))
        })
        let hydrator = FakeMediaHydrator(
            delay: .milliseconds(20),
            results: results
        )
        let coordinator = MediaHydrationCoordinator(
            hydrator: hydrator,
            maximumConcurrentHydrations: 3
        )
        let progress = HydrationProgressBox()

        let outcomes = await coordinator.hydrate(refs) { update in
            progress.append(update.fraction)
        }
        let maximumObservedConcurrency = await hydrator.maximumObservedConcurrency

        XCTAssertEqual(outcomes.count, refs.count)
        XCTAssertEqual(maximumObservedConcurrency, 3)
        XCTAssertTrue(outcomes.allSatisfy { $0.state != .cancelled })
        XCTAssertEqual(Set(outcomes.map(\.state)), [.localOriginal, .lowResolution, .unavailable])
        XCTAssertTrue(progress.snapshot.allSatisfy { (0...1).contains($0) })
    }

    func testCancellationProducesTypedTerminalOutcomesAndStopsAdmission() async {
        let refs = makeRefs(count: 20)
        let hydrator = FakeMediaHydrator(
            delay: .seconds(1),
            results: [:]
        )
        let coordinator = MediaHydrationCoordinator(
            hydrator: hydrator,
            maximumConcurrentHydrations: 2
        )
        let task = Task {
            await coordinator.hydrate(refs)
        }
        try? await Task.sleep(for: .milliseconds(40))
        task.cancel()

        let outcomes = await task.value
        let maximumObservedConcurrency = await hydrator.maximumObservedConcurrency
        XCTAssertEqual(outcomes.count, refs.count)
        XCTAssertTrue(outcomes.allSatisfy { outcome in
            switch outcome.state {
            case .localOriginal, .lowResolution, .unavailable, .cancelled:
                return true
            }
        })
        XCTAssertTrue(outcomes.contains(where: { $0.state == .cancelled }))
        XCTAssertLessThanOrEqual(maximumObservedConcurrency, 2)
    }

    func testNonterminalServiceResultIsNormalizedToUnavailable() async {
        let ref = makeRefs(count: 1)[0]
        let hydrator = FakeMediaHydrator(
            delay: .zero,
            results: [
                ref.stableKey: MediaAvailabilityResult(
                    status: .downloading,
                    progress: 0.5
                ),
            ]
        )
        let coordinator = MediaHydrationCoordinator(hydrator: hydrator)

        let outcome = await coordinator.hydrate([ref]).first
        XCTAssertEqual(outcome?.state, .unavailable)
        XCTAssertEqual(outcome?.availability?.status, .unavailable)
    }

    private func makeRefs(count: Int) -> [MediaRef] {
        (0..<count).map { index in
            MediaRef(
                globalKey: "cloud:hydration-\(index)",
                mediaType: index.isMultiple(of: 4) ? .video : .photo
            )
        }
    }
}
