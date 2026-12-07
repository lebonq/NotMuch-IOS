import Foundation
import XCTest
@testable import NotMuchRustIOS

final class OfflineMailboxTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // 2026-12-04 12:00 UTC
    private let now = Date(timeIntervalSince1970: 1_796_385_600)

    private func date(_ text: String) -> Date { MailStyle.parse(text)! }

    private func matches(_ query: String, _ message: OfflineMessage) -> Bool? {
        OfflineQuery.parse(query).matches(message, now: now, calendar: calendar)
    }

    func testTagsAndBooleanOperators() {
        let inbox = OfflineMessage(id: "a", tags: ["inbox", "unread"])
        let archived = OfflineMessage(id: "b", tags: ["work"])
        XCTAssertEqual(matches("tag:inbox", inbox), true)
        XCTAssertEqual(matches("tag:inbox", archived), false)
        XCTAssertEqual(matches("is:unread", inbox), true)
        XCTAssertEqual(matches("tag:inbox and not tag:unread", inbox), false)
        XCTAssertEqual(matches("tag:inbox -tag:unread", inbox), false)
        XCTAssertEqual(matches("tag:inbox OR tag:work", archived), true)
        XCTAssertEqual(matches("(tag:inbox or tag:work) and not tag:spam", archived), true)
        XCTAssertEqual(matches("*", archived), true)
        XCTAssertEqual(matches("", archived), true)
    }

    func testUnknownFieldsStayUndecided() {
        let message = OfflineMessage(id: "a", tags: ["inbox"])
        XCTAssertNil(matches("folder:Work/INBOX", message))
        XCTAssertNil(matches("tag:inbox and path:Work/**", message))
        // A decided false wins over an undecided term in an AND, a decided true in an OR.
        XCTAssertEqual(matches("tag:spam and folder:Work", message), false)
        XCTAssertEqual(matches("tag:inbox or folder:Work", message), true)
        XCTAssertNil(matches("not folder:Work", message))
        XCTAssertEqual(OfflineQuery.parse("(tag:inbox"), .unknown)
    }

    func testTextFields() {
        let message = OfflineMessage(
            id: "one@example.test", threadId: "thread-1", subject: "Project update",
            sender: "studio@example.test", senderName: "Studio North",
            recipients: ["alex@example.test"], body: "The sketches are ready."
        )
        XCTAssertEqual(matches("from:studio", message), true)
        XCTAssertEqual(matches("from:\"Studio North\"", message), true)
        XCTAssertEqual(matches("to:alex@example.test", message), true)
        XCTAssertEqual(matches("subject:project", message), true)
        XCTAssertEqual(matches("sketch*", message), true)
        XCTAssertEqual(matches("invoice", message), false)
        XCTAssertEqual(matches("id:one@example.test", message), true)
        XCTAssertEqual(matches("thread:thread-1", message), true)
    }

    func testDates() {
        let message = OfflineMessage(id: "a", date: date("2026-11-18T09:42:00Z"))
        XCTAssertEqual(matches("date:2026-11-04..", message), true)
        XCTAssertEqual(matches("date:2026-11-19..", message), false)
        XCTAssertEqual(matches("date:..2026-11-18", message), true)
        XCTAssertEqual(matches("date:2026-11", message), true)
        XCTAssertEqual(matches("date:2026-11-01..2026-11-17", message), false)
        XCTAssertEqual(matches("date:1M..", message), true)
        XCTAssertEqual(matches("date:7d..", message), false)
        XCTAssertEqual(matches("date:yesterday..", message), false)
        XCTAssertNil(matches("date:someday..", message))
        XCTAssertNil(matches("date:2026-11-04..", OfflineMessage(id: "b")))
    }

    // MARK: Rows

    private func conversation(_ id: String, _ messages: [(id: String, tags: [String], date: String)]) throws -> MailConversation {
        let items = messages.map { message -> String in
            let tags = message.tags.map { "\"" + $0 + "\"" }.joined(separator: ",")
            return """
            {"id":"\(message.id)","thread_id":"\(id)","subject":"Subject \(id)","sender":"s@example.test",
             "sender_name":"Sender","date":"\(message.date)","tags":[\(tags)],
             "details":{"to":[],"cc":[],"attachments":[],"body_error":null},
             "body":"Body","folded_body":"Body","hidden_lines":0,"has_html":false}
            """
        }
        let json = "{\"id\":\"\(id)\",\"subject\":\"Subject \(id)\",\"skipped\":0,\"messages\":[\(items.joined(separator: ","))]}"
        return try MailServer.decode(MailConversation.self, from: Data(json.utf8))
    }

    func testSavedInboxMailShowsWithoutServer() throws {
        let saved = [
            try conversation("t1", [("m1", ["inbox", "unread"], "2026-11-18T09:00:00Z"), ("m2", ["sent"], "2026-11-18T10:00:00Z")]),
            try conversation("t2", [("m3", ["archive"], "2026-11-20T09:00:00Z")]),
            try conversation("t3", [("m4", ["inbox"], "2026-11-25T09:00:00Z")])
        ]
        var scope = SearchScope()
        let messages = OfflineMailbox.rows(saved, scope: scope, remembered: [], now: now, calendar: calendar)
        XCTAssertEqual(messages.map(\.id), ["m4", "m1"])
        XCTAssertEqual(messages.map(\.unread), [false, true])

        scope.threaded = true
        let threads = OfflineMailbox.rows(saved, scope: scope, remembered: [], now: now, calendar: calendar)
        XCTAssertEqual(threads.map(\.id), ["t3", "t1"])
        XCTAssertEqual(threads.last?.count, 2)
        XCTAssertEqual(threads.last?.message.id, "m1")
        XCTAssertEqual(threads.last?.unread, true)
    }

    func testUndecidedQueriesUseTheRememberedListing() throws {
        let saved = [
            try conversation("t1", [("m1", ["inbox"], "2026-11-18T09:00:00Z")]),
            try conversation("t2", [("m2", ["inbox"], "2026-11-19T09:00:00Z")])
        ]
        var scope = SearchScope()
        scope.query = "folder:Work/INBOX"
        XCTAssertEqual(OfflineMailbox.rows(saved, scope: scope, remembered: ["m:m2", "t:t2"]).map(\.id), ["m2"])

        // An account's filter is the server's: only mail it listed for the account shows.
        scope = SearchScope()
        scope.account = "Work"
        XCTAssertEqual(OfflineMailbox.rows(saved, scope: scope, remembered: ["m:m1", "t:t1"]).map(\.id), ["m1"])
        // With the sync's account lists, an account view no longer needs a remembered listing.
        let membership = AccountMembership(checked: ["m1", "m2"], members: ["Work": ["m2"]])
        XCTAssertEqual(OfflineMailbox.rows(saved, scope: scope, remembered: [], membership: membership).map(\.id), ["m2"])
        XCTAssertEqual(membership.contains("m9", account: "Work"), nil, "outside the synced period")
        XCTAssertEqual(membership.contains("m1", account: "Home"), nil, "account not listed")

        // A saved copy that no longer matches is not shown, even if it was listed before.
        scope = SearchScope()
        scope.query = "tag:archive"
        XCTAssertEqual(OfflineMailbox.rows(saved, scope: scope, remembered: ["m:m1"]).map(\.id), [])
    }

    func testRememberedIdentifiers() {
        let summary = MailSummary(id: "m1", threadId: "t1", subject: "", sender: "", senderName: "", date: nil, tags: [], snippet: nil)
        let row = MailboxRow(id: "t1", message: summary, count: 1, unread: false)
        XCTAssertEqual(OfflineMailbox.remembered([row]), ["m:m1", "t:t1"])
        var scope = SearchScope()
        scope.account = "Work"
        XCTAssertEqual(OfflineMailbox.key(scope), "Work\u{1F}tag:inbox")
    }

    func testUnreachableErrors() {
        XCTAssertTrue(OfflineMailbox.isUnreachable(URLError(.notConnectedToInternet)))
        XCTAssertTrue(OfflineMailbox.isUnreachable(URLError(.timedOut)))
        XCTAssertFalse(OfflineMailbox.isUnreachable(MailError("Server error")))
    }
}
