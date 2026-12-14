import XCTest
@testable import NotMuchRustIOS

final class NotificationTests: XCTestCase {
    private func page(_ json: String) throws -> ArrivalPage {
        try MailServer.decode(ArrivalPage.self, from: Data(json.utf8))
    }

    private func arrival(_ id: String?, sender: String = "Alex Morgan", subject: String = "Plans", more: Int = 0) -> String {
        let message = id.map { "\"\($0)\"" } ?? "null"
        let thread = id.map { "\"thread-\($0)\"" } ?? "null"
        return """
        {"seq":1,"message_id":\(message),"thread_id":\(thread),"sender":"\(sender)","subject":"\(subject)","date":0,"more":\(more)}
        """
    }

    private func document(_ arrivals: [String], omitted: Int = 0) -> String {
        """
        {"cursor":"boot:4","gap":false,"omitted":\(omitted),"arrivals":[\(arrivals.joined(separator: ","))],
         "available":true,"error":null,"enabled":true,"quiet":false,"sound":false,"hide_content":false}
        """
    }

    func testEachArrivalBecomesOneNotificationThatOpensItsThread() throws {
        let alerts = NotificationContract.alerts(for: try page(document([
            arrival("a@example.test"),
            arrival("b@example.test", sender: " ", subject: "Hello"),
            arrival("c@example.test", sender: "", subject: "")
        ])))
        XCTAssertEqual(alerts.map(\.title), ["Alex Morgan", "Unknown sender", "New mail"])
        XCTAssertEqual(alerts.map(\.body), ["Plans", "Hello", "One new message"])
        let untitled = NotificationContract.alerts(for: try page(document([arrival("d@example.test", subject: "")])))
        XCTAssertEqual(untitled.map(\.body), ["(no subject)"])
        let hidden = try page(document([arrival("e@example.test")]).replacingOccurrences(
            of: "\"hide_content\":false", with: "\"hide_content\":true"))
        XCTAssertEqual(NotificationContract.alerts(for: hidden).map(\.title), ["New mail"])
        XCTAssertEqual(alerts[0].identifier, "mail-a@example.test")
        XCTAssertEqual(alerts[0].threadId, "thread-a@example.test")
        XCTAssertEqual(alerts[0].messageId, "a@example.test")
    }

    func testBurstsKeepTheNewestAndSummarizeTheRest() throws {
        let many = (0..<12).map { arrival("m\($0)") } + [arrival(nil, more: 5)]
        let alerts = NotificationContract.alerts(for: try page(document(many, omitted: 3)))
        XCTAssertEqual(alerts.count, NotificationContract.maxAlerts + 1)
        XCTAssertNil(alerts[0].threadId)
        XCTAssertEqual(alerts[0].body, "12 more new messages")
        XCTAssertEqual(alerts.last?.messageId, "m11")
        XCTAssertTrue(NotificationContract.alerts(for: try page(document([]))).isEmpty)
    }

    func testFirstCheckAsksForABaselineThenFollowsTheCursor() {
        XCTAssertEqual(NotificationContract.query(cursor: nil), [])
        XCTAssertEqual(NotificationContract.query(cursor: "boot:4"), [URLQueryItem(name: "after", value: "boot:4")])
    }

    func testServerPreferencesRoundTripWithSnakeCaseKeys() throws {
        let data = Data("""
        {"reader":{},"hide_notification_content":true,"notifications":{"enabled":true,"scope":"folders",
         "folders":["Work"],"muted_accounts":["Personal"],"quiet_hours":true,"quiet_start":"22:00","quiet_end":"07:00"}}
        """.utf8)
        let document = try MailServer.decode(NotificationPreferenceDocument.self, from: data)
        let preferences = try XCTUnwrap(document.notifications)
        XCTAssertEqual(document.hideNotificationContent, true)
        XCTAssertEqual(preferences.mutedAccounts, ["Personal"])
        XCTAssertEqual(preferences.scope, "folders")
        let encoded = try XCTUnwrap(String(data: MailServer.json(preferences), encoding: .utf8))
        XCTAssertTrue(encoded.contains("\"muted_accounts\""))
        XCTAssertTrue(encoded.contains("\"quiet_start\":\"22:00\""))
    }

    func testQuietHourClockValues() {
        XCTAssertEqual(NotificationPreferences.minutes("22:00"), 1320)
        XCTAssertEqual(NotificationPreferences.minutes("07:05"), 425)
        XCTAssertNil(NotificationPreferences.minutes("25:00"))
        XCTAssertNil(NotificationPreferences.minutes("7"))
        XCTAssertEqual(NotificationPreferences.time(425), "07:05")
        XCTAssertEqual(NotificationPreferences.time(1440 + 60), "01:00")
    }

    func testQuietOrDisabledPagesStaySilent() throws {
        let base = document([arrival("a@example.test")])
        let quiet = try page(base.replacingOccurrences(of: "\"quiet\":false", with: "\"quiet\":true"))
        XCTAssertTrue(NotificationContract.alerts(for: quiet).isEmpty)
        let off = try page(base.replacingOccurrences(of: "\"enabled\":true", with: "\"enabled\":false"))
        XCTAssertTrue(NotificationContract.alerts(for: off).isEmpty)
        let quietGap = try page(base.replacingOccurrences(of: "\"quiet\":false", with: "\"quiet\":true")
            .replacingOccurrences(of: "\"gap\":false", with: "\"gap\":true"))
        XCTAssertTrue(NotificationContract.alerts(for: quietGap).isEmpty)
    }

    func testGapPostsOneStableSummary() throws {
        let gap = try page(document([arrival("a@example.test")]).replacingOccurrences(of: "\"gap\":false", with: "\"gap\":true"))
        let alerts = NotificationContract.alerts(for: gap)
        XCTAssertEqual(alerts.count, 2)
        XCTAssertEqual(alerts[0].identifier, "mail-gap-boot:4")
        XCTAssertTrue(alerts[0].body.contains("may not have been announced"))
        XCTAssertNil(alerts[0].threadId)
        let hidden = try page(document([]).replacingOccurrences(of: "\"gap\":false", with: "\"gap\":true")
            .replacingOccurrences(of: "\"hide_content\":false", with: "\"hide_content\":true"))
        XCTAssertEqual(NotificationContract.alerts(for: hidden).count, 1)
    }
}
