import XCTest
@testable import NotMuchRustIOS

final class RecipientInputTests: XCTestCase {
    func testCommaAfterExistingAddress() {
        let stored = RecipientInput.applying(typed: "camille@example.test,", to: "camille@example.test")
        XCTAssertEqual(stored, "camille@example.test,")
        let next = RecipientInput.applying(typed: " ", to: stored)
        XCTAssertEqual(next, "camille@example.test, ")
        let typed = RecipientInput.applying(typed: "stu", to: next)
        XCTAssertEqual(typed, "camille@example.test, stu")
        XCTAssertEqual(RecipientInput(typed).query, "stu")
        XCTAssertEqual(QuoteFold.recipientTokens(RecipientInput(typed).prefix), ["camille@example.test"])
    }

    func testStaleFieldTextDoesNotDuplicateChip() {
        // The focused field still holds the pre-comma text, so the next keystroke repeats the address.
        let stored = "camille@example.test,"
        let result = RecipientInput.applying(typed: "camille@example.test, stu", to: stored)
        XCTAssertEqual(result, "camille@example.test, stu")
        XCTAssertEqual(QuoteFold.recipientTokens(RecipientInput(result).prefix), ["camille@example.test"])
    }

    func testPasteSeveralAddresses() {
        let result = RecipientInput.applying(typed: "a@x.test, b@x.test", to: "")
        XCTAssertEqual(result, "a@x.test, b@x.test")
        XCTAssertEqual(RecipientInput(result).query, "b@x.test")
        let appended = RecipientInput.applying(typed: "c@x.test, d@x.test", to: "z@x.test,")
        XCTAssertEqual(appended, "z@x.test, c@x.test, d@x.test")
    }

    func testSuggestionInsertion() {
        let input = RecipientInput("camille@example.test, stu")
        let match = RecipientInput.Match(name: "Studio North", address: "studio@north.test")
        XCTAssertEqual(input.inserting(match), "camille@example.test, Studio North <studio@north.test>, ")
        XCTAssertEqual(RecipientInput("stu").inserting(match), "Studio North <studio@north.test>, ")
    }
}
