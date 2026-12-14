import XCTest
@testable import NotMuchRustIOS

final class ReaderParityTests: XCTestCase {
    // MARK: Earlier from sender (same outputs as protocol::mail::earlier_from_sender_query)

    func testEarlierQueryMatchesRust() {
        XCTAssertEqual(
            EarlierFromSender.query(sender: "camille@example.test", messageID: "a81f@example.test", before: 1000),
            "from:\"camille@example.test\" and date:..@999 and not id:\"a81f@example.test\""
        )
    }

    func testEarlierQueryTrimsAndDoublesQuotes() {
        XCTAssertEqual(
            EarlierFromSender.query(sender: "  A \"B\" <a@x.test> ", messageID: "id\"1", before: 5),
            "from:\"A \"\"B\"\" <a@x.test>\" and date:..@4 and not id:\"id\"\"1\""
        )
    }

    func testEarlierQueryRejectsEmptyAndControlCharacters() {
        XCTAssertNil(EarlierFromSender.query(sender: "   ", messageID: "x", before: 5))
        XCTAssertNil(EarlierFromSender.query(sender: "a@x\u{0A}b", messageID: "x", before: 5))
        XCTAssertNil(EarlierFromSender.query(sender: "a\u{0007}b@x", messageID: "x", before: 5))
        XCTAssertNil(EarlierFromSender.allQuery(sender: ""))
    }

    func testAllFromSenderQuery() {
        XCTAssertEqual(EarlierFromSender.allQuery(sender: "camille@example.test"), "from:\"camille@example.test\"")
        XCTAssertEqual(EarlierFromSender.allQuery(sender: "a\"b@x"), "from:\"a\"\"b@x\"")
    }

    // MARK: Trusted verdicts

    private func header(_ id: String?, _ results: [(String, String, String?)]) -> AuthHeader {
        AuthHeader(authservId: id, results: results.map { AuthResult(method: $0.0, result: $0.1, domain: $0.2) }, raw: nil)
    }

    func testOnlyTrustedServerGivesVerdicts() {
        let headers = [
            header("evil.example", [("spf", "pass", "evil.example")]),
            header("MX.Example.Test", [("spf", "pass", "example.test"), ("dkim", "fail", nil)]),
        ]
        let summary = AuthVerdicts.summarize(headers, trustedIDs: ["mx.example.test"])
        XCTAssertEqual(summary.trustedServer, "MX.Example.Test")
        XCTAssertEqual(summary.trusted.map(\.label), ["SPF", "DKIM"])
        XCTAssertEqual(summary.trusted.map(\.tone), [.pass, .fail])
        XCTAssertEqual(summary.unverifiedServers, ["evil.example"])
        XCTAssertEqual(summary.unverified.count, 1)
    }

    func testNoTrustedVerdictWhenNothingConfigured() {
        let summary = AuthVerdicts.summarize([header("mx.example.test", [("spf", "pass", nil)])], trustedIDs: [])
        XCTAssertNil(summary.trustedServer)
        XCTAssertTrue(summary.trusted.isEmpty)
        XCTAssertEqual(summary.unverifiedServers, ["mx.example.test"])
    }

    func testMissingServerIDIsNeverTrusted() {
        let summary = AuthVerdicts.summarize([header(nil, [("spf", "pass", nil)])], trustedIDs: [""])
        XCTAssertNil(summary.trustedServer)
        XCTAssertEqual(summary.unverifiedServers, ["unknown server"])
    }

    func testTones() {
        XCTAssertEqual(AuthVerdicts.tone("PASS"), .pass)
        XCTAssertEqual(AuthVerdicts.tone("permerror"), .fail)
        XCTAssertEqual(AuthVerdicts.tone("softfail"), .neutral)
        XCTAssertEqual(AuthVerdicts.tone("none"), .neutral)
    }

    func testDetailsDecodeNewFieldsAndOldPayloads() throws {
        let old = #"{"to":[],"cc":[],"attachments":[]}"#
        XCTAssertNil(try MailServer.decode(MailDetails.self, from: Data(old.utf8)).authHeaders)
        let new = #"{"to":[],"cc":[],"attachments":[],"message_id":"m@x","list_id":"l.x","auth_headers":[{"authserv_id":"mx","results":[{"method":"spf","result":"pass","domain":"x"}],"raw":"r"}]}"#
        let details = try MailServer.decode(MailDetails.self, from: Data(new.utf8))
        XCTAssertEqual(details.messageId, "m@x")
        XCTAssertEqual(details.authHeaders?.first?.authservId, "mx")
        XCTAssertEqual(details.authHeaders?.first?.results.first?.method, "spf")
    }

    // MARK: Unread filter

    func testUnreadFilterKeepsOpenMessage() {
        let items = [(id: "a", unread: false), (id: "b", unread: true), (id: "c", unread: false), (id: "d", unread: true)]
        XCTAssertEqual(ConversationFilter.visibleIDs(items, unreadOnly: false, openID: "a"), ["a", "b", "c", "d"])
        XCTAssertEqual(ConversationFilter.visibleIDs(items, unreadOnly: true, openID: "c"), ["b", "c", "d"])
        XCTAssertEqual(ConversationFilter.visibleIDs(items, unreadOnly: true, openID: "b"), ["b", "d"])
    }

    // MARK: Find

    func testTextFindCountsCaseAndDiacriticInsensitive() {
        let text = "Train one\nthe TRAIN to the coast\nCafé und cafe\nnothing"
        XCTAssertEqual(TextFind.hits(in: text, query: "train").map(\.line), [0, 1])
        XCTAssertEqual(TextFind.hits(in: text, query: "cafe").count, 2)
        XCTAssertEqual(TextFind.hits(in: text, query: "  ").count, 0)
        XCTAssertEqual(TextFind.hits(in: "aaaa", query: "aa").count, 2)
        let hit = TextFind.hits(in: text, query: "coast")[0]
        XCTAssertEqual(hit, TextFind.Hit(line: 1, location: 17, length: 5))
    }

    func testFindStepWrapsAndSummary() {
        XCTAssertEqual(TextFind.step(current: 2, count: 3, forward: true), 0)
        XCTAssertEqual(TextFind.step(current: 0, count: 3, forward: false), 2)
        XCTAssertEqual(TextFind.step(current: 0, count: 0, forward: true), 0)
        XCTAssertEqual(TextFind.summary(current: 1, count: 7, query: "x"), "2 of 7")
        XCTAssertEqual(TextFind.summary(current: 0, count: 0, query: "x"), "No matches")
        XCTAssertEqual(TextFind.summary(current: 0, count: 0, query: ""), "")
    }

    func testZoomRange() {
        XCTAssertEqual(ReaderZoom.clamped(0.1), 0.5)
        XCTAssertEqual(ReaderZoom.clamped(5), 2)
        XCTAssertEqual(ReaderZoom.clamped(1.25), 1.25)
    }

    func testRemoteImagesAreNeverAllowedOverPlainHTTP() {
        XCTAssertEqual(FormattedMessageView.imageSources(remoteAllowed: false), "data:")
        XCTAssertEqual(FormattedMessageView.imageSources(remoteAllowed: true), "data: https:")
    }
}
