import Foundation

/// A place the map search offered for a name.
public struct TripPlaceCandidate: Hashable, Sendable {
    public var name: String
    public var address: String?
    public var coordinate: FootprintCoordinate
    public var mapItemIdentifier: String?
    public var area: String?
    public var category: TripPlaceCategory?

    public init(
        name: String,
        address: String? = nil,
        coordinate: FootprintCoordinate,
        mapItemIdentifier: String? = nil,
        area: String? = nil,
        category: TripPlaceCategory? = nil
    ) {
        self.name = name
        self.address = address
        self.coordinate = coordinate
        self.mapItemIdentifier = mapItemIdentifier
        self.area = area
        self.category = category
    }
}

/// Which candidate a name most likely means, and whether the user should look.
public struct TripPlaceMatch: Equatable, Sendable {
    public enum Doubt: Equatable, Sendable {
        /// Several places carry the name.
        case several(Int)
        /// The best candidate's name is not the guide's, or the guide was vague.
        case unsure
        case notFound
    }

    /// Best first, nearby only. Empty when nothing was found.
    public var candidates: [TripPlaceCandidate]
    public var doubt: Doubt?

    public var best: TripPlaceCandidate? { candidates.first }

    public init(candidates: [TripPlaceCandidate], doubt: Doubt?) {
        self.candidates = candidates
        self.doubt = doubt
    }

    /// A day trip stays well within this of the city's centre.
    public static let searchRadius = 150_000.0
    /// Same-named places closer than this are one place listed twice.
    private static let sameSpot = 300.0

    public static func judge(
        names: [String],
        confidence: Double,
        candidates: [TripPlaceCandidate],
        near center: FootprintCoordinate?
    ) -> TripPlaceMatch {
        let nearby = candidates.filter { candidate in
            candidate.coordinate.isValid
                && (center.map { $0.distance(to: candidate.coordinate) <= searchRadius } ?? true)
        }
        guard !nearby.isEmpty else { return TripPlaceMatch(candidates: [], doubt: .notFound) }
        let wanted = names.map(normalized).filter { !$0.isEmpty }
        let scored = nearby.map { candidate in
            (candidate, wanted.map { similarity($0, normalized(candidate.name)) }.max() ?? 0)
        }
        // Keeps the map's own order among equally good names.
        let ranked = scored.enumerated().sorted { a, b in
            a.element.1 == b.element.1 ? a.offset < b.offset : a.element.1 > b.element.1
        }.map(\.element)
        var distinct: [TripPlaceCandidate] = []
        for (candidate, score) in ranked where score == ranked[0].1 {
            if !distinct.contains(where: { $0.coordinate.distance(to: candidate.coordinate) < sameSpot }) {
                distinct.append(candidate)
            }
        }
        let doubt: Doubt? = if ranked[0].1 < 0.5 || confidence < 0.6 {
            .unsure
        } else if distinct.count > 1 {
            .several(distinct.count)
        } else {
            nil
        }
        return TripPlaceMatch(candidates: ranked.map(\.0), doubt: doubt)
    }

    static func normalized(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber }
    }

    /// 1 for the same name, high when one holds the other, otherwise the share
    /// of character pairs in common.
    static func similarity(_ a: String, _ b: String) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        if a == b { return 1 }
        if (a.count >= 2 && b.contains(a)) || (b.count >= 2 && a.contains(b)) { return 0.8 }
        func pairs(_ text: String) -> Set<String> {
            let characters = Array(text)
            return Set(characters.indices.dropLast().map { String(characters[$0...($0 + 1)]) })
        }
        let x = pairs(a), y = pairs(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        return 2 * Double(x.intersection(y).count) / Double(x.count + y.count) * 0.75
    }
}
