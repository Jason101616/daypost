import Foundation

public protocol MediaOriginalHydrating: Sendable {
    func hydrateOriginal(
        for ref: MediaRef,
        progress: (@Sendable (Double) -> Void)?
    ) async -> MediaAvailabilityResult
}

public enum MediaHydrationTerminalState: String, Equatable, Sendable {
    case localOriginal
    case lowResolution
    case unavailable
    case cancelled
}

public struct MediaHydrationOutcome: Equatable, Sendable {
    public var ref: MediaRef
    public var state: MediaHydrationTerminalState
    public var availability: MediaAvailabilityResult?

    public init(
        ref: MediaRef,
        state: MediaHydrationTerminalState,
        availability: MediaAvailabilityResult?
    ) {
        self.ref = ref
        self.state = state
        self.availability = availability
    }
}

public struct MediaHydrationProgress: Equatable, Sendable {
    public var ref: MediaRef
    public var fraction: Double

    public init(ref: MediaRef, fraction: Double) {
        self.ref = ref
        self.fraction = min(max(fraction, 0), 1)
    }
}

public actor MediaHydrationCoordinator {
    public nonisolated let maximumConcurrentHydrations: Int
    private let hydrator: any MediaOriginalHydrating

    public init(
        hydrator: any MediaOriginalHydrating,
        maximumConcurrentHydrations: Int = 3
    ) {
        self.hydrator = hydrator
        self.maximumConcurrentHydrations = max(1, maximumConcurrentHydrations)
    }

    public func hydrate(
        _ refs: [MediaRef],
        progress: (@Sendable (MediaHydrationProgress) -> Void)? = nil
    ) async -> [MediaHydrationOutcome] {
        let candidates = JournalMediaRefMerge.merge(refs)
        guard !candidates.isEmpty else { return [] }
        var outcomes: [MediaHydrationOutcome?] = Array(
            repeating: nil,
            count: candidates.count
        )
        await withTaskGroup(of: (Int, MediaHydrationOutcome).self) { group in
            var nextIndex = 0
            let initialCount = min(
                maximumConcurrentHydrations,
                candidates.count
            )
            for index in 0..<initialCount {
                let ref = candidates[index]
                group.addTask { [hydrator] in
                    (
                        index,
                        await Self.hydrateOne(
                            ref,
                            hydrator: hydrator,
                            progress: progress
                        )
                    )
                }
                nextIndex += 1
            }

            while let (index, outcome) = await group.next() {
                outcomes[index] = outcome
                guard nextIndex < candidates.count else { continue }
                let submittedIndex = nextIndex
                let ref = candidates[submittedIndex]
                group.addTask { [hydrator] in
                    (
                        submittedIndex,
                        await Self.hydrateOne(
                            ref,
                            hydrator: hydrator,
                            progress: progress
                        )
                    )
                }
                nextIndex += 1
            }
        }
        return outcomes.enumerated().map { index, outcome in
            outcome ?? MediaHydrationOutcome(
                ref: candidates[index],
                state: .cancelled,
                availability: nil
            )
        }
    }

    private static func hydrateOne(
        _ ref: MediaRef,
        hydrator: any MediaOriginalHydrating,
        progress: (@Sendable (MediaHydrationProgress) -> Void)?
    ) async -> MediaHydrationOutcome {
        guard !Task.isCancelled else {
            return MediaHydrationOutcome(
                ref: ref,
                state: .cancelled,
                availability: nil
            )
        }
        let result = await hydrator.hydrateOriginal(for: ref) { fraction in
            guard !Task.isCancelled else { return }
            progress?(MediaHydrationProgress(ref: ref, fraction: fraction))
        }
        guard !Task.isCancelled else {
            return MediaHydrationOutcome(
                ref: ref,
                state: .cancelled,
                availability: nil
            )
        }
        let normalized: MediaAvailabilityResult
        let state: MediaHydrationTerminalState
        switch result.status {
        case .localOriginal:
            normalized = result
            state = .localOriginal
        case .lowRes:
            normalized = result
            state = .lowResolution
        case .unavailable:
            normalized = result
            state = .unavailable
        case .iCloud, .downloading:
            normalized = MediaAvailabilityResult(
                status: .unavailable,
                detail: "Hydration service returned without a terminal state"
            )
            state = .unavailable
        }
        return MediaHydrationOutcome(
            ref: ref,
            state: state,
            availability: normalized
        )
    }
}
