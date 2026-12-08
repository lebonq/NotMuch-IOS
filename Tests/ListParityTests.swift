import XCTest
@testable import NotMuchRustIOS

final class ListParityTests: XCTestCase {
    func testChipsDropSystemHiddenAndViewedTags() {
        let tags = ["unread", "attachment", "work", "secret", "inbox", "work", "family"]
        XCTAssertEqual(
            TagChips.visible(tags, hidden: ["secret"], viewing: "inbox"),
            ["work", "family"]
        )
        XCTAssertEqual(TagChips.visible([], hidden: [], viewing: nil), [])
    }

    func testChipOverflowShowsTwoThenCount() {
        let parts = TagChips.split(["a", "b", "c", "d"])
        XCTAssertEqual(parts.shown, ["a", "b"])
        XCTAssertEqual(parts.more, 2)
        XCTAssertEqual(TagChips.split(["a"]).more, 0)
        XCTAssertEqual(TagChips.split(["a", "b", "c"], limit: 10).shown.count, 3)
    }

    func testExactTagQueryDetection() {
        XCTAssertEqual(TagChips.exactTag(inQuery: "tag:work"), "work")
        XCTAssertEqual(TagChips.exactTag(inQuery: "  (tag:work) "), "work")
        XCTAssertEqual(TagChips.exactTag(inQuery: "tag:\"to do\""), "to do")
        XCTAssertNil(TagChips.exactTag(inQuery: "tag:work and tag:home"))
        XCTAssertNil(TagChips.exactTag(inQuery: "tag:work from:sam"))
        XCTAssertNil(TagChips.exactTag(inQuery: "from:sam"))
        XCTAssertNil(TagChips.exactTag(inQuery: "tag:"))
    }

    func testAccountColourMatchesRustFnv() {
        // Derived with the Rust algorithm: FNV-1a 64 modulo 12 into LABEL_SWATCHES.
        XCTAssertEqual(MailStyle.accountHex("Personal"), 0xF76B15)
        XCTAssertEqual(MailStyle.accountHex("Work"), 0xE5484D)
        XCTAssertEqual(MailStyle.accountHex("lebonq@example.test"), 0x6E56CF)
        XCTAssertEqual(MailStyle.accountSwatchIndex("Gmail"), 1)
    }

    func testSelectUnreadAndRead() {
        let rows = [row("a", unread: true), row("b", unread: false), row("c", unread: true)]
        XCTAssertEqual(RowSelection.unread(rows), ["a", "c"])
        XCTAssertEqual(RowSelection.read(rows), ["b"])
    }

    func testListStartParsing() {
        XCTAssertEqual(ListStart.parse(nil), .inbox)
        XCTAssertEqual(ListStart.parse("junk"), .inbox)
        XCTAssertEqual(ListStart.parse("last-search"), .lastSearch)
        XCTAssertEqual(ListStart.parse("smart-folder:Receipts"), .smartFolder("Receipts"))
        XCTAssertEqual(ListStart.parse("smart-folder:"), .inbox)
        let folders = [Mailbox(name: "Receipts", query: "tag:receipts")]
        XCTAssertEqual(ListStart.smartFolder("Receipts").query(lastSearch: nil, folders: folders), "tag:receipts")
        XCTAssertEqual(ListStart.smartFolder("Gone").query(lastSearch: nil, folders: folders), "tag:inbox")
        XCTAssertEqual(ListStart.lastSearch.query(lastSearch: " from:sam ", folders: []), "from:sam")
        XCTAssertEqual(ListStart.lastSearch.query(lastSearch: "", folders: []), "tag:inbox")
        XCTAssertEqual(ListStart.inbox.query(lastSearch: "x", folders: folders), "tag:inbox")
    }

    private func row(_ id: String, unread: Bool) -> MailboxRow {
        let summary = MailSummary(
            id: id, threadId: id, subject: "s", sender: "a@b.test", senderName: "A", date: nil, tags: [], snippet: nil
        )
        return MailboxRow(id: id, message: summary, count: nil, unread: unread)
    }
}
