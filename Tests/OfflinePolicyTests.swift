import Foundation
import XCTest
@testable import NotMuchRustIOS

final class OfflinePolicyTests: XCTestCase {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // 2026-12-04 12:00 UTC
    private let now = Date(timeIntervalSince1970: 1_796_385_600)

    func testQueries() {
        var policy = OfflinePolicy()
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-04..")
        policy.window = .recent
        XCTAssertNil(policy.query(now: now, calendar: calendar))
        policy.window = .week
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-27..")
        policy.window = .month
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-04..")
        policy.window = .threeMonths
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-09-04..")
        policy.window = .custom(
            from: Date(timeIntervalSince1970: 1_796_385_600 - 86_400 * 10), to: now)
        XCTAssertEqual(policy.query(now: now, calendar: calendar), "date:2026-11-24..2026-12-04")
    }

    func testLimits() {
        var policy = OfflinePolicy()
        policy.window = .recent
        XCTAssertEqual(policy.maxEntries, 50)
        XCTAssertEqual(policy.maxBytes, 25 * 1024 * 1024)
        policy.window = .month
        policy.limitMB = 250
        XCTAssertEqual(policy.maxEntries, Int.max)
        XCTAssertEqual(policy.maxBytes, 250 * 1024 * 1024)
    }

    func testSettingsFromOlderVersionsKeepTheirPeriod() throws {
        let old = Data(#"{"window":{"month":{}},"includeAttachments":false,"limitMB":1000}"#.utf8)
        let policy = try JSONDecoder().decode(OfflinePolicy.self, from: old)
        XCTAssertEqual(policy.window, .month)
        XCTAssertEqual(policy.limitMB, 1000)
        XCTAssertTrue(policy.attachmentsWifiOnly)
    }

    func testReplacementStoreDropsSavedConversationAndAttachment() async throws {
        let session = UUID().uuidString
        let cache = ConversationCache.shared
        try await cache.observe(revision: "first:3", session: session)
        try await cache.store(Data("fixture".utf8), threadID: "thread", session: session)
        try await cache.storeAttachment(Data([1, 2, 3]), threadID: "thread", messageID: "test@example.test", index: 0, session: session)

        try await cache.observe(revision: "first:4", session: session)
        let retained = try await cache.usage(session: session)
        XCTAssertEqual(retained.conversations, 1)
        XCTAssertEqual(retained.attachmentBytes, 3)

        try await cache.observe(revision: "replacement:1", session: session)
        let cleared = try await cache.usage(session: session)
        XCTAssertEqual(cleared.conversations, 0)
        XCTAssertEqual(cleared.attachments, 0)
        try await cache.clear(session: session)
    }

    func testAttachmentsWaitForWiFiButMailDoesNot() {
        var policy = OfflinePolicy()
        policy.window = .month
        XCTAssertFalse(OfflineContent.downloadsAttachments(policy, metered: false))
        policy.includeAttachments = true
        XCTAssertTrue(OfflineContent.downloadsAttachments(policy, metered: false))
        XCTAssertFalse(OfflineContent.downloadsAttachments(policy, metered: true))
        policy.attachmentsWifiOnly = false
        XCTAssertTrue(OfflineContent.downloadsAttachments(policy, metered: true))
    }

    private func row(_ id: String, thread: String, tags: [String]) -> MailboxRow {
        let summary = MailSummary(id: id, threadId: thread, subject: "", sender: "", senderName: "", date: nil, tags: tags, snippet: nil)
        return MailboxRow(id: id, message: summary, count: nil, unread: false)
    }

    func testThreadStampsFollowMessagesAndLabels() {
        let base = OfflineContent.stamps([
            row("m3", thread: "t2", tags: ["inbox"]),
            row("m1", thread: "t1", tags: ["inbox", "unread"]),
            row("m2", thread: "t1", tags: ["sent"])
        ])
        XCTAssertEqual(base.map(\.threadID), ["t2", "t1"])
        // Same messages in another order and tag order: same stamp.
        let reordered = OfflineContent.stamps([
            row("m2", thread: "t1", tags: ["sent"]),
            row("m1", thread: "t1", tags: ["unread", "inbox"])
        ])
        XCTAssertEqual(reordered.first?.stamp, base[1].stamp)
        // A label change or a new message changes the stamp.
        let relabelled = OfflineContent.stamps([row("m1", thread: "t1", tags: ["inbox"]), row("m2", thread: "t1", tags: ["sent"])])
        XCTAssertNotEqual(relabelled.first?.stamp, base[1].stamp)
        let grown = OfflineContent.stamps([
            row("m1", thread: "t1", tags: ["inbox", "unread"]), row("m2", thread: "t1", tags: ["sent"]),
            row("m4", thread: "t1", tags: ["inbox"])
        ])
        XCTAssertNotEqual(grown.first?.stamp, base[1].stamp)
    }

    func testCodableRoundTrip() throws {
        var policy = OfflinePolicy()
        policy.window = .custom(from: now, to: now.addingTimeInterval(3600))
        policy.limitMB = 1000
        let data = try JSONEncoder().encode(policy)
        XCTAssertEqual(try JSONDecoder().decode(OfflinePolicy.self, from: data), policy)
    }

    func testAConversationLargerThanTheLimitIsSkippedNotStoppedAt() {
        XCTAssertEqual(OfflineContent.fit(size: 300, used: 0, limit: 100), .skip)
        XCTAssertEqual(OfflineContent.fit(size: 300, used: 90, limit: 100), .skip)
        // One that fits the limit but not what is left still ends the download.
        XCTAssertEqual(OfflineContent.fit(size: 20, used: 90, limit: 100), .stop)
        XCTAssertEqual(OfflineContent.fit(size: 10, used: 90, limit: 100), .take)
        XCTAssertEqual(OfflineContent.fit(size: 100, used: 0, limit: 100), .take)
    }

    func testContentMessageNamesWhatWasLeftOut() {
        XCTAssertNil(OfflineContent.message(stopped: false, skipped: 0))
        XCTAssertEqual(
            OfflineContent.message(stopped: false, skipped: 1),
            "1 conversation is larger than the storage limit and not saved.")
        XCTAssertEqual(
            OfflineContent.message(stopped: true, skipped: 2),
            "Storage limit reached: the newest mail that fits is kept. 2 conversations are larger than the storage limit and not saved.")
    }
}
