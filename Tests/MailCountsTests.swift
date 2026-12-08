import Foundation
import XCTest
@testable import NotMuchRustIOS

final class MailCountsTests: XCTestCase {
    func testRefineKeepsBaseQueryVerbatim() {
        XCTAssertEqual(ScopeChip.all.refine("tag:inbox"), "tag:inbox")
        XCTAssertEqual(ScopeChip.unread.refine("tag:inbox"), "(tag:inbox) and is:unread")
        XCTAssertEqual(ScopeChip.attachment.refine(" from:a or from:b "), "(from:a or from:b) and tag:attachment")
        XCTAssertEqual(ScopeChip.unread.refine(""), "is:unread")
        XCTAssertEqual(ScopeChip.unread.refine("*"), "is:unread")
    }

    func testChipBodyListsAllChipsInOrder() throws {
        let data = try MailCounts.chipBody(base: "tag:inbox", account: "Work")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["account"] as? String, "Work")
        let queries = try XCTUnwrap(json["queries"] as? [[String: String]])
        XCTAssertEqual(queries.map { $0["query"] }, ["tag:inbox", "(tag:inbox) and is:unread", "(tag:inbox) and tag:attachment"])
    }

    func testChipTotalsIgnoreMismatchedAnswers() throws {
        let good = try JSONDecoder().decode(MailCounts.Response.self, from: Data(
            #"{"queries":[{"name":"q0","total":9},{"name":"q1","total":4},{"name":"q2","total":null}]}"#.utf8))
        XCTAssertEqual(MailCounts.chipTotals(good), [.all: 9, .unread: 4])
        let bad = try JSONDecoder().decode(MailCounts.Response.self, from: Data(#"{"queries":[{"name":"x","total":1}]}"#.utf8))
        XCTAssertTrue(MailCounts.chipTotals(bad).isEmpty)
    }

    func testUnreadBodiesChunkAndMapBack() throws {
        let queries = (0..<30).map { "tag:t\($0)" }
        let bodies = try MailCounts.unreadBodies(queries: queries, account: nil)
        XCTAssertEqual(bodies.count, 2)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bodies[0]) as? [String: Any])
        XCTAssertTrue(json["account"] is NSNull)
        let response = try JSONDecoder().decode(MailCounts.Response.self, from: Data(
            #"{"queries":[{"name":"q0","total":3},{"name":"q1","total":null}]}"#.utf8))
        XCTAssertEqual(MailCounts.unreadByQuery(response, queries: ["tag:a", "tag:b"]), ["tag:a": 3])
    }
}
