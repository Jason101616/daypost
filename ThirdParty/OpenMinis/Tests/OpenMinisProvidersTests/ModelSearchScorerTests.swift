import XCTest
import OpenMinisProviders

/// The model picker's search ranking (upstream GH#272), as Daypost's picker uses it.
final class ModelSearchScorerTests: XCTestCase {
    private func ranked(_ ids: [String], _ query: String) -> [String] {
        ids.map { ($0, ModelSearchScorer.score($0, query: query)) }
            .filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
    }

    func testExactThenPrefixThenWordThenSubstringThenLooseMatch() {
        let ids = ["xclaudex", "c-l-a-u-d-e", "claude", "anthropic/claude-sonnet-5.5", "claude-sonnet-5-5", "gpt-6.2-sol"]
        XCTAssertEqual(
            ranked(ids, "claude"),
            ["claude", "claude-sonnet-5-5", "anthropic/claude-sonnet-5.5", "xclaudex", "c-l-a-u-d-e"]
        )
    }

    func testWordsSplitOnHyphensSlashesAndDots() {
        XCTAssertEqual(ModelSearchScorer.score("claude-sonnet-5-5", query: "sonnet") / 100, 8)
        XCTAssertEqual(ModelSearchScorer.score("openai/gpt-6.2-sol", query: "sol") / 100, 8)
    }

    func testAnEmptySearchKeepsEverythingAndANonMatchIsDropped() {
        XCTAssertGreaterThan(ModelSearchScorer.score("anything", query: ""), 0)
        XCTAssertEqual(ModelSearchScorer.score("gemini-3.8-flash", query: "opus"), 0)
        XCTAssertEqual(
            ModelSearchScorer.bestScore(of: ["Anthropic", "claude-opus-5-5"], query: "claude-opus-5-5"),
            ModelSearchScorer.Tier.exact.rawValue
        )
    }
}
