import XCTest
@testable import NotMuchRustIOS

final class QuoteFoldTests: XCTestCase {
    func testNoQuoteLeavesBodyUntouched() {
        let result = QuoteFold.split("Hello\nWorld")
        XCTAssertEqual(result.main, "Hello\nWorld")
        XCTAssertEqual(result.quoted, "")
    }

    func testSplitsAtFirstQuotedLineWithAttribution() {
        let body = "Thanks\n\nOn Mon, Bob wrote:\n> hi\n> there"
        let result = QuoteFold.split(body)
        XCTAssertEqual(result.main, "Thanks\n")
        XCTAssertEqual(result.quoted, "On Mon, Bob wrote:\n> hi\n> there")
        XCTAssertEqual(result.main + "\n" + result.quoted, body)
    }

    func testRecipientTokensRespectQuotes() {
        XCTAssertEqual(QuoteFold.recipientTokens("\"A, B\" <a@x>, c@y, "), ["\"A, B\" <a@x>", "c@y"])
    }
}
