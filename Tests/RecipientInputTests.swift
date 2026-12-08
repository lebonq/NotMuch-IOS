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

final class ComposeRedesignTests: XCTestCase {
    func testCopySummaryNamesRecipientsAndNeverNeedsDeletion() {
        let cc = "Family <family@x.test>"
        let bcc = ""
        XCTAssertEqual(CopyFields.summary(cc: cc, bcc: bcc), "Cc: Family \u{00B7} Bcc: \u{2014}")
        // Summarising reads the fields only; both strings are untouched.
        XCTAssertEqual(cc, "Family <family@x.test>")
        XCTAssertEqual(CopyFields.summary(cc: "a@x.test, b@x.test", bcc: "c@x.test"),
                       "Cc: a@x.test +1 \u{00B7} Bcc: c@x.test")
        XCTAssertNil(CopyFields.summary(cc: "", bcc: " "))
    }

    func testSendReviewTitleAndRows() {
        XCTAssertEqual(SendReview.recipientCount(to: "a@x.test, \"B, C\" <b@x.test>", cc: "c@x.test", bcc: ""), 3)
        XCTAssertEqual(SendReview.title(recipientCount: 1), "Send to 1 recipient?")
        XCTAssertEqual(SendReview.title(recipientCount: 3), "Send to 3 recipients?")
        let rows = SendReview.rows(from: "me@x.test", to: "a@x.test", subject: "", attachments: [])
        XCTAssertEqual(rows.map(\.label), ["From", "To", "Subject", "Attachments"])
        XCTAssertEqual(rows[2].value, "(No subject)")
        XCTAssertEqual(rows[3].value, "None")
    }

    func testSuggestionSectionsGroupContactsGroupsAndMail() throws {
        let json = """
        {"entries": [{"name": "Family Doc", "email": "doc@example.test"}], "groups": {"Family": ["a@example.test", "b@example.test"]}}
        """
        let book = try ContactBook.decode(Data(json.utf8))
        let mail = [CorrespondentSuggestions.Correspondent(name: "Fam Friend", address: "fam@example.test", count: 3, last: 0),
                    CorrespondentSuggestions.Correspondent(name: "Family Doc", address: "doc@example.test", count: 1, last: 0)]
        let sections = RecipientInput("fam").sections(book: book, history: mail)
        XCTAssertEqual(sections.map(\.title), ["Contacts", "Groups", "From your mail"])
        XCTAssertEqual(sections[1].matches.first?.addressCount, 2)
        XCTAssertEqual(sections[2].matches.map(\.address), ["fam@example.test"])
    }
}
