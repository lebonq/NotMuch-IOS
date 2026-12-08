import Foundation
import XCTest
@testable import NotMuchRustIOS

final class ContactsTests: XCTestCase {
    private let bookJSON = """
    {
      "entries": [
        {"name": "Jane Doe", "email": "jane@example.test",
         "additional_emails": ["jane@work.test"], "phones": ["+33 1 23"], "organization": ["Acme"]},
        {"name": "", "email": "bob@example.test"}
      ],
      "groups": {"team_a": ["jane@example.test", "bob@example.test"]}
    }
    """

    func testBookDecodesAllFieldsAndKeepsGroupNames() throws {
        let book = try ContactBook.decode(Data(bookJSON.utf8))
        XCTAssertEqual(book.entries.count, 2)
        XCTAssertEqual(book.entries[0].additionalEmails, ["jane@work.test"])
        XCTAssertEqual(book.entries[0].phones, ["+33 1 23"])
        XCTAssertEqual(book.entries[0].organization, ["Acme"])
        XCTAssertEqual(book.entries[1].additionalEmails, [])
        XCTAssertEqual(book.groups["team_a"]?.count, 2)
    }

    func testPutBodyUsesServerFieldNamesAndRoundTrips() throws {
        let book = try ContactBook.decode(Data(bookJSON.utf8))
        let body = try book.requestBody()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["entries", "groups"])
        let entries = try XCTUnwrap(object["entries"] as? [[String: Any]])
        XCTAssertEqual(Set(entries[1].keys), ["name", "email", "additional_emails", "phones", "organization"])
        XCTAssertNotNil((object["groups"] as? [String: Any])?["team_a"])
        XCTAssertEqual(try ContactBook.decode(body), book)
    }

    func testImportPreviewDecodes() throws {
        let data = Data("""
        {"token": "t-1", "expires_in_seconds": 300,
         "report": {"added": 2, "merged": 1, "preserved_names": 1, "preserved_organizations": 0, "merged_groups": 3},
         "book": \(bookJSON)}
        """.utf8)
        let preview = try ContactImportPreview.decode(data)
        XCTAssertEqual(preview.token, "t-1")
        XCTAssertEqual(preview.report.added, 2)
        XCTAssertEqual(preview.report.mergedGroups, 3)
        XCTAssertEqual(preview.book.entries.count, 2)
    }

    func testImportConfirmationBody() throws {
        let body = try JSONEncoder().encode(ContactImportConfirmation(token: "t", confirm: true, merge: false))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(object["token"] as? String, "t")
        XCTAssertEqual(object["confirm"] as? Bool, true)
    }

    func testAutocompleteStillMatchesAdditionalEmailsAndGroups() throws {
        let book = try ContactBook.decode(Data(bookJSON.utf8))
        let byWork = RecipientInput("jane@wo").matches(book)
        XCTAssertEqual(byWork.map(\.address), ["jane@work.test"])
        let byGroup = RecipientInput("team").matches(book)
        XCTAssertEqual(byGroup.first?.address, "jane@example.test, bob@example.test")
    }

    private let enzoJSON = """
    {"entries": [{"name": "Enzo Martin", "email": "enzo@example.test"}], "groups": {}}
    """

    private func complete(_ typed: String) throws -> String {
        let book = try ContactBook.decode(Data(enzoJSON.utf8))
        let input = RecipientInput(typed)
        let match = try XCTUnwrap(input.matches(book).first)
        return input.inserting(match)
    }

    func testSelectingSuggestionReplacesFragmentWithFullRecipient() throws {
        XCTAssertEqual(try complete("enz"), "Enzo Martin <enzo@example.test>, ")
    }

    func testSelectingSuggestionKeepsPreviousRecipients() throws {
        XCTAssertEqual(try complete("a@x.test, enz"), "a@x.test, Enzo Martin <enzo@example.test>, ")
    }

    func testSelectingSuggestionIsCaseInsensitive() throws {
        XCTAssertEqual(try complete("ENZ"), "Enzo Martin <enzo@example.test>, ")
        XCTAssertEqual(try complete("ENZO@EX"), "Enzo Martin <enzo@example.test>, ")
    }

    func testSelectingSuggestionWithTrailingSpaces() throws {
        XCTAssertEqual(try complete("enz "), "Enzo Martin <enzo@example.test>, ")
        XCTAssertEqual(try complete("a@x.test,  enz "), "a@x.test, Enzo Martin <enzo@example.test>, ")
    }

    func testAdditionalEmailsSplitAndJoinRoundTrip() {
        XCTAssertEqual(ContactEditing.splitEmails("a@x.test\n b@x.test ;c@x.test,\n\n"), ["a@x.test", "b@x.test", "c@x.test"])
        XCTAssertEqual(ContactEditing.joinEmails(["a@x.test", "b@x.test"]), "a@x.test\nb@x.test")
        XCTAssertEqual(ContactEditing.splitEmails(ContactEditing.joinEmails(["a@x.test", "b@x.test"])), ["a@x.test", "b@x.test"])
        XCTAssertEqual(ContactEditing.splitEmails(""), [])
    }

    func testAddingMembersValidatesAndReportsProblems() {
        let result = ContactEditing.add("new@x.test, bad, A@x.test", to: ["a@x.test"])
        XCTAssertEqual(result.members, ["a@x.test", "new@x.test"])
        XCTAssertEqual(result.invalid, ["bad"])
        XCTAssertEqual(result.duplicates, ["A@x.test"])
        XCTAssertNotNil(ContactEditing.message(for: result))
        let clean = ContactEditing.add("ok@x.test", to: [])
        XCTAssertNil(ContactEditing.message(for: clean))
        XCTAssertEqual(clean.members, ["ok@x.test"])
    }

    func testAddressCountLabel() {
        XCTAssertEqual(ContactEditing.addressCount(1), "1 address")
        XCTAssertEqual(ContactEditing.addressCount(3), "3 addresses")
    }
}
