import XCTest
@testable import NotMuchRustIOS

final class SearchQueryTests: XCTestCase {
    func testInsertIntoEmpty() {
        XCTAssertEqual(SearchQuery.insert("from:", into: ""), "from:")
    }

    func testInsertAddsSeparator() {
        XCTAssertEqual(SearchQuery.insert("to:", into: "from:ann"), "from:ann to:")
    }

    func testInsertKeepsExistingSpace() {
        XCTAssertEqual(SearchQuery.insert("tag:", into: "from:ann "), "from:ann tag:")
    }

    func testAliases() {
        XCTAssertEqual(SearchQuery.insert("is:unread", into: ""), "tag:unread")
        XCTAssertEqual(SearchQuery.insert("has:attachment", into: "from:a"), "from:a tag:attachment")
    }

    func testPushNewestFirstAndDeduplicated() {
        var list = RecentQueries.push("a", into: [])
        list = RecentQueries.push("b", into: list)
        list = RecentQueries.push("a", into: list)
        XCTAssertEqual(list, ["a", "b"])
    }

    func testPushLimitAndBlank() {
        var list: [String] = []
        for index in 0..<10 { list = RecentQueries.push("q\(index)", into: list, limit: 8) }
        XCTAssertEqual(list.count, 8)
        XCTAssertEqual(list.first, "q9")
        XCTAssertEqual(RecentQueries.push("  ", into: list, limit: 8), list)
    }
}
