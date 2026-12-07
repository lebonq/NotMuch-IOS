import XCTest
@testable import NotMuchRustIOS

final class TagSuggestionsTests: XCTestCase {
    func testNoTokenWhenOtherOperatorOrTrailingSpace() {
        XCTAssertNil(TagSuggestions.activeToken(in: "from:ann"))
        XCTAssertNil(TagSuggestions.activeToken(in: "tag:inbox "))
        XCTAssertNil(TagSuggestions.activeToken(in: ""))
    }

    func testTokenAtEndKeepsPrefix() {
        let query = "from:ann tag:wo"
        let token = TagSuggestions.activeToken(in: query)
        XCTAssertEqual(token?.prefix, "wo")
        XCTAssertEqual(token?.negated, false)
        XCTAssertEqual(token.map { String(query[$0.start...]) }, "tag:wo")
    }

    func testNegatedAndEmptyPrefix() {
        let token = TagSuggestions.activeToken(in: "-tag:")
        XCTAssertEqual(token?.negated, true)
        XCTAssertEqual(token?.prefix, "")
    }

    func testQuotedPrefixWithSpace() {
        XCTAssertEqual(TagSuggestions.activeToken(in: "tag:\"to d")?.prefix, "to d")
    }

    func testRankingByCountThenPrefixThenName() {
        let result = TagSuggestions.rank(
            names: ["work", "network", "Workshop", "other"],
            counts: ["work": 5, "network": 5, "Workshop": 5, "other": 9],
            prefix: "wor"
        )
        // "other" does not contain "wor"; ties on count: prefix matches first, then name.
        XCTAssertEqual(result.items.map(\.name), ["Workshop", "work", "network"])
        XCTAssertEqual(result.matched, 3)
        XCTAssertEqual(result.total, 4)
        XCTAssertFalse(result.capped)
    }

    func testHigherCountWins() {
        let result = TagSuggestions.rank(names: ["a1", "a2"], counts: ["a2": 3], prefix: "A")
        XCTAssertEqual(result.items.map(\.name), ["a2", "a1"])
    }

    func testCapAtTwenty() {
        let names = (0..<30).map { "label\($0)" }
        let result = TagSuggestions.rank(names: names, counts: [:], prefix: "")
        XCTAssertEqual(result.items.count, 20)
        XCTAssertEqual(result.matched, 30)
        XCTAssertTrue(result.capped)
        XCTAssertEqual(TagSuggestions.header(result), "20 most used labels of 30")
    }

    func testHeaderWhenNotCapped() {
        let result = TagSuggestions.rank(names: ["a", "b"], counts: [:], prefix: "")
        XCTAssertEqual(TagSuggestions.header(result), "Labels \u{00B7} 2")
    }

    func testReplaceKeepsRestOfQuery() {
        let query = "from:ann@example.test tag:wo"
        let token = TagSuggestions.activeToken(in: query)!
        XCTAssertEqual(
            TagSuggestions.replace(token, in: query, with: "work"), "from:ann@example.test tag:work "
        )
    }

    func testReplaceKeepsNegationAndQuotes() {
        let query = "-tag:to"
        let token = TagSuggestions.activeToken(in: query)!
        XCTAssertEqual(TagSuggestions.replace(token, in: query, with: "to do"), "-tag:\"to do\" ")
    }

    func testCountsBodiesChunkAt100() throws {
        let names = (0..<250).map { "l\($0)" } + ["", "bad\nname"]
        let bodies = try TagSuggestions.countsBodies(names: names)
        XCTAssertEqual(bodies.count, 3)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        XCTAssertEqual((first["labels"] as? [String])?.count, 100)
        XCTAssertTrue(first["account"] is NSNull)
    }
}
