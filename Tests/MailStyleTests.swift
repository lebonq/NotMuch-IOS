import XCTest
@testable import NotMuchRustIOS

final class MailStyleTests: XCTestCase {
    func testSystemTagsAreHidden() {
        XCTAssertEqual(MailStyle.userTags(["inbox", "project", "unread", "family"]), ["project", "family"])
    }

    func testInitials() {
        XCTAssertEqual(MailStyle.initials("Studio North"), "SN")
        XCTAssertEqual(MailStyle.initials("alex@example.test"), "A")
        XCTAssertEqual(MailStyle.initials("Camille Anne Laurent"), "CA")
        XCTAssertEqual(MailStyle.initials(""), "?")
    }

    func testListDateIsShortAndNeverRaw() {
        let raw = "2026-11-18T09:42:00+00:00"
        let now = MailStyle.parse("2026-12-04T12:00:00+00:00")!
        let text = MailStyle.listDate(raw, now: now)
        XCTAssertFalse(text.contains("2026"))
        XCTAssertFalse(text.isEmpty)
        XCTAssertEqual(MailStyle.listDate("2026-12-03T10:00:00+00:00", now: now), "Yesterday")
        XCTAssertEqual(MailStyle.listDate(nil), "")
    }
}
