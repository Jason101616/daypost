import Foundation

public enum JournalMediaRefMerge {
    /// Stable-order merge used before metadata refresh commands. Matching media
    /// are enriched in place, so same-count discoveries can still carry new
    /// identifiers, dimensions, locations, or availability without duplicates.
    public static func merge(_ refs: [MediaRef]) -> [MediaRef] {
        var merged: [MediaRef?] = []
        var indexByKey: [MediaIdentityKey: Int] = [:]
        var keysByIndex: [Set<MediaIdentityKey>] = []
        for ref in refs {
            let incomingKeys = ref.identityKeys
            var matchingIndexes: [Int] = []
            matchingIndexes.reserveCapacity(incomingKeys.count)
            for key in incomingKeys {
                guard let index = indexByKey[key], !matchingIndexes.contains(index) else {
                    continue
                }
                matchingIndexes.append(index)
            }
            guard let targetIndex = matchingIndexes.min() else {
                let index = merged.count
                merged.append(ref)
                keysByIndex.append(incomingKeys)
                for key in incomingKeys {
                    indexByKey[key] = index
                }
                continue
            }

            var canonical = merged[targetIndex] ?? ref
            var canonicalKeys = keysByIndex[targetIndex]
            for duplicateIndex in matchingIndexes.sorted() where duplicateIndex != targetIndex {
                if let duplicate = merged[duplicateIndex] {
                    canonical = canonical.mergedPreferringCurrentDeviceData(with: duplicate)
                }
                for key in keysByIndex[duplicateIndex] {
                    indexByKey[key] = targetIndex
                    canonicalKeys.insert(key)
                }
                merged[duplicateIndex] = nil
                keysByIndex[duplicateIndex] = []
            }
            canonical = canonical.mergedPreferringCurrentDeviceData(with: ref)
            canonicalKeys.formUnion(incomingKeys)
            canonicalKeys.formUnion(canonical.identityKeys)
            merged[targetIndex] = canonical
            keysByIndex[targetIndex] = canonicalKeys
            for key in canonicalKeys {
                indexByKey[key] = targetIndex
            }
        }
        return merged.compactMap { $0 }
    }
}
