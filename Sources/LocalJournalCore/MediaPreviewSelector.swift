import Foundation

/// An immutable, session-scoped media sequence for full-screen preview.
///
/// Building the sequence is near-linear even when several identity keys refer
/// to the same media. Navigation and lookup are constant-time after creation,
/// so drag frames never need to rebuild or scan the entry's media collection.
public struct MediaPreviewSequence: Sendable {
    public let refs: [MediaRef]

    private let indexByStableKey: [String: Int]
    private let indexByIdentityKey: [MediaIdentityKey: Int]

    public init(refs sourceRefs: [MediaRef], ensuring requiredRef: MediaRef? = nil) {
        self.init(
            refs: sourceRefs,
            ensuring: requiredRef,
            sortChronologically: false
        )
    }

    private init(
        refs sourceRefs: [MediaRef],
        ensuring requiredRef: MediaRef?,
        sortChronologically: Bool
    ) {
        var candidates = sourceRefs
        if let requiredRef {
            candidates.append(requiredRef)
        }

        guard !candidates.isEmpty else {
            refs = []
            indexByStableKey = [:]
            indexByIdentityKey = [:]
            return
        }

        var unionFind = MediaPreviewIdentityUnionFind(count: candidates.count)
        var firstCandidateByIdentityKey: [MediaIdentityKey: Int] = [:]
        firstCandidateByIdentityKey.reserveCapacity(candidates.count * 2)

        for (candidateIndex, ref) in candidates.enumerated() {
            for key in ref.identityKeys {
                if let existingIndex = firstCandidateByIdentityKey[key] {
                    unionFind.union(candidateIndex, existingIndex)
                } else {
                    firstCandidateByIdentityKey[key] = candidateIndex
                }
            }
        }

        var sequenceRefs: [MediaRef] = []
        sequenceRefs.reserveCapacity(candidates.count)
        var sequenceIndexByRoot: [Int: Int] = [:]
        sequenceIndexByRoot.reserveCapacity(candidates.count)
        var sequenceIndexByCandidate = Array(repeating: 0, count: candidates.count)

        for candidateIndex in candidates.indices {
            let root = unionFind.root(of: candidateIndex)
            let sequenceIndex: Int
            if let existingIndex = sequenceIndexByRoot[root] {
                sequenceIndex = existingIndex
                sequenceRefs[sequenceIndex] = sequenceRefs[sequenceIndex]
                    .mergedPreferringCurrentDeviceData(
                        with: candidates[candidateIndex]
                    )
            } else {
                sequenceIndex = sequenceRefs.count
                sequenceIndexByRoot[root] = sequenceIndex
                sequenceRefs.append(candidates[candidateIndex])
            }
            sequenceIndexByCandidate[candidateIndex] = sequenceIndex
        }

        if sortChronologically {
            let oldIndexes = sequenceRefs.indices.sorted {
                Self.chronologicalOrder(
                    sequenceRefs[$0],
                    sequenceRefs[$1]
                )
            }
            var newIndexByOldIndex = Array(
                repeating: 0,
                count: sequenceRefs.count
            )
            for (newIndex, oldIndex) in oldIndexes.enumerated() {
                newIndexByOldIndex[oldIndex] = newIndex
            }
            sequenceRefs = oldIndexes.map { sequenceRefs[$0] }
            sequenceIndexByCandidate = sequenceIndexByCandidate.map {
                newIndexByOldIndex[$0]
            }
        }

        var stableKeyIndex: [String: Int] = [:]
        var identityKeyIndex: [MediaIdentityKey: Int] = [:]
        stableKeyIndex.reserveCapacity(candidates.count)
        identityKeyIndex.reserveCapacity(firstCandidateByIdentityKey.count)
        for (candidateIndex, ref) in candidates.enumerated() {
            let sequenceIndex = sequenceIndexByCandidate[candidateIndex]
            stableKeyIndex[ref.stableKey] = sequenceIndex
            for key in ref.identityKeys {
                identityKeyIndex[key] = sequenceIndex
            }
        }
        for (sequenceIndex, ref) in sequenceRefs.enumerated() {
            stableKeyIndex[ref.stableKey] = sequenceIndex
            for key in ref.identityKeys {
                identityKeyIndex[key] = sequenceIndex
            }
        }

        refs = sequenceRefs
        indexByStableKey = stableKeyIndex
        indexByIdentityKey = identityKeyIndex
    }

    /// Builds the frozen presentation order used by full-screen preview.
    ///
    /// Identity grouping is near-linear and the chronological ordering is a
    /// single O(M log M) sort. Callers with very large collections can run
    /// this pure, Sendable operation off the main actor before publishing the
    /// immutable sequence.
    public static func chronologicallySorted(
        refs sourceRefs: [MediaRef],
        ensuring requiredRef: MediaRef? = nil
    ) -> MediaPreviewSequence {
        MediaPreviewSequence(
            refs: sourceRefs,
            ensuring: requiredRef,
            sortChronologically: true
        )
    }

    public var count: Int { refs.count }

    public func ref(at index: Int) -> MediaRef? {
        guard refs.indices.contains(index) else { return nil }
        return refs[index]
    }

    public func index(of ref: MediaRef) -> Int? {
        if let index = indexByStableKey[ref.stableKey] {
            return index
        }
        for key in ref.identityKeys {
            if let index = indexByIdentityKey[key] {
                return index
            }
        }
        return nil
    }

    private static func chronologicalOrder(_ lhs: MediaRef, _ rhs: MediaRef) -> Bool {
        switch (lhs.creationDate, rhs.creationDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate < rhsDate
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        default:
            return lhs.stableKey < rhs.stableKey
        }
    }
}

public struct MediaPreviewLoadToken: Sendable, Hashable {
    public let generation: UInt64
    public let stableKey: String

    public init(generation: UInt64, stableKey: String) {
        self.generation = generation
        self.stableKey = stableKey
    }
}

/// A small value-type fence used to reject late PhotoKit/AVFoundation results.
public struct MediaPreviewGenerationFence: Sendable {
    public private(set) var currentToken: MediaPreviewLoadToken

    public init(initialStableKey: String) {
        currentToken = MediaPreviewLoadToken(generation: 1, stableKey: initialStableKey)
    }

    @discardableResult
    public mutating func advance(to stableKey: String) -> MediaPreviewLoadToken {
        currentToken = MediaPreviewLoadToken(
            generation: currentToken.generation &+ 1,
            stableKey: stableKey
        )
        return currentToken
    }

    public func accepts(_ token: MediaPreviewLoadToken) -> Bool {
        token == currentToken
    }
}

private struct MediaPreviewIdentityUnionFind {
    private var parents: [Int]
    private var ranks: [UInt8]

    init(count: Int) {
        parents = Array(0..<count)
        ranks = Array(repeating: 0, count: count)
    }

    mutating func root(of index: Int) -> Int {
        let parent = parents[index]
        guard parent != index else { return index }
        let root = root(of: parent)
        parents[index] = root
        return root
    }

    mutating func union(_ lhs: Int, _ rhs: Int) {
        let lhsRoot = root(of: lhs)
        let rhsRoot = root(of: rhs)
        guard lhsRoot != rhsRoot else { return }

        if ranks[lhsRoot] < ranks[rhsRoot] {
            parents[lhsRoot] = rhsRoot
        } else if ranks[lhsRoot] > ranks[rhsRoot] {
            parents[rhsRoot] = lhsRoot
        } else {
            parents[rhsRoot] = lhsRoot
            ranks[lhsRoot] &+= 1
        }
    }
}

public enum MediaPreviewSelector {
    public static func previewRefs(from refs: [MediaRef], maxCount: Int = 4) -> [MediaRef] {
        guard maxCount > 0 else { return [] }
        let candidates = deduped(refs)
        let ordered = candidates
            .map(rankedRef)
            .sorted(by: rankedPreferredOrder)
        guard candidates.count > maxCount else {
            return ordered.map(\.ref)
        }

        var selected: [MediaRef] = []
        let photoCount = ordered.lazy.filter { $0.ref.mediaType == .photo }.count

        appendBest(
            from: ordered,
            matching: { $0.ref.mediaType == .photo && $0.ref.hasLocation && !$0.likelyScreenshot },
            into: &selected,
            maxCount: maxCount
        )
        let firstOrientation = selected.first.map(orientation(of:))
        appendBest(
            from: ordered,
            matching: {
                $0.ref.mediaType == .photo
                    && Optional($0.orientation) != firstOrientation
                    && !$0.likelyScreenshot
            },
            into: &selected,
            maxCount: maxCount
        )

        if selected.count < maxCount,
           let bestVideo = ordered.first(where: { $0.ref.mediaType == .video }),
           photoCount < maxCount || selected.count >= 2 {
            append(bestVideo.ref, into: &selected, maxCount: maxCount)
        }

        appendBest(
            from: ordered,
            matching: { $0.ref.mediaType == .photo && !$0.likelyScreenshot },
            into: &selected,
            maxCount: maxCount
        )
        appendBest(from: ordered, matching: { _ in true }, into: &selected, maxCount: maxCount)

        return selected
    }

    private static func appendBest(
        from refs: [RankedRef],
        matching predicate: (RankedRef) -> Bool,
        into selected: inout [MediaRef],
        maxCount: Int
    ) {
        for ranked in refs where predicate(ranked) {
            append(ranked.ref, into: &selected, maxCount: maxCount)
            if selected.count >= maxCount { return }
        }
    }

    private static func append(_ ref: MediaRef, into selected: inout [MediaRef], maxCount: Int) {
        guard selected.count < maxCount,
              !selected.contains(where: { $0.stableKey == ref.stableKey || $0.representsSameMedia(as: ref) })
        else { return }
        selected.append(ref)
    }

    private static func deduped(_ refs: [MediaRef]) -> [MediaRef] {
        var result: [MediaRef] = []
        var seenKeys: Set<MediaIdentityKey> = []
        for ref in refs {
            let keys = ref.identityKeys
            guard seenKeys.isDisjoint(with: keys) else {
                continue
            }
            seenKeys.formUnion(keys)
            result.append(ref)
        }
        return result
    }

    private struct RankedRef {
        var ref: MediaRef
        var score: Int
        var likelyScreenshot: Bool
        var orientation: Orientation
    }

    private static func rankedRef(_ ref: MediaRef) -> RankedRef {
        let normalizedFilename = (ref.filename ?? "").lowercased()
        let likelyScreenshot = isLikelyScreenshot(ref, normalizedFilename: normalizedFilename)
        var value = 0
        switch ref.mediaType {
        case .photo:
            value += 90
        case .video:
            value += 42
        case .unknown:
            value += 5
        }

        if ref.hasLocation { value += 18 }
        if ref.resolvedAvailabilityStatus == .localOriginal { value += 8 }
        if likelyScreenshot { value -= 65 }
        if isLikelyExportDerivative(normalizedFilename: normalizedFilename) { value -= 25 }
        if isLowResolution(ref) { value -= 35 }
        if isExtremeAspectRatio(ref) { value -= 25 }
        if normalizedFilename.hasPrefix("img_") { value += 6 }
        if ref.pixelWidth != nil && ref.pixelHeight != nil { value += 4 }

        return RankedRef(
            ref: ref,
            score: value,
            likelyScreenshot: likelyScreenshot,
            orientation: orientation(of: ref)
        )
    }

    private static func rankedPreferredOrder(_ lhs: RankedRef, _ rhs: RankedRef) -> Bool {
        if lhs.score != rhs.score { return lhs.score > rhs.score }
        switch (lhs.ref.creationDate, rhs.ref.creationDate) {
        case let (lhsDate?, rhsDate?) where lhsDate != rhsDate:
            return lhsDate < rhsDate
        case (.some, nil):
            return true
        case (nil, .some):
            return false
        default:
            return lhs.ref.stableKey < rhs.ref.stableKey
        }
    }

    private static func isLikelyScreenshot(
        _ ref: MediaRef,
        normalizedFilename: String
    ) -> Bool {
        if normalizedFilename.contains("screenshot") || normalizedFilename.contains("screen shot") {
            return true
        }
        if normalizedFilename.hasSuffix(".png") { return true }
        guard let width = ref.pixelWidth, let height = ref.pixelHeight else { return false }
        return min(width, height) <= 1400 && max(width, height) >= 2500 && ref.mediaType == .photo
    }

    private static func isLikelyExportDerivative(normalizedFilename: String) -> Bool {
        normalizedFilename.contains("singular_display")
            || normalizedFilename.hasPrefix("photo-")
            || normalizedFilename.hasPrefix("video-")
    }

    private static func isLowResolution(_ ref: MediaRef) -> Bool {
        guard let width = ref.pixelWidth, let height = ref.pixelHeight else { return false }
        return min(width, height) < 900 || width * height < 1_200_000
    }

    private static func isExtremeAspectRatio(_ ref: MediaRef) -> Bool {
        guard let width = ref.pixelWidth, let height = ref.pixelHeight, width > 0, height > 0 else { return false }
        let ratio = Double(max(width, height)) / Double(min(width, height))
        return ratio > 2.3
    }

    private enum Orientation {
        case landscape
        case portrait
        case square
        case unknown
    }

    private static func orientation(of ref: MediaRef) -> Orientation {
        guard let width = ref.pixelWidth, let height = ref.pixelHeight, width > 0, height > 0 else {
            return .unknown
        }
        let ratio = Double(width) / Double(height)
        if ratio > 1.18 { return .landscape }
        if ratio < 0.85 { return .portrait }
        return .square
    }
}
