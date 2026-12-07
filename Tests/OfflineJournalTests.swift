import Foundation
import XCTest
@testable import NotMuchRustIOS

final class OfflineJournalTests: XCTestCase {
    private func entry(add: [String] = [], remove: [String] = [], observed: [String: [String]]) -> JournalEntry {
        JournalEntry(
            id: "op", path: ["tags"], ids: Array(observed.keys).sorted(), add: add, remove: remove,
            observed: observed, threads: ["m1": "t1", "m2": "t2"], subjects: ["m1": "Hello"],
            label: "Labels", createdAt: Date(timeIntervalSince1970: 0)
        )
    }

    func testEntryAppliesItsLabels() {
        let change = entry(add: ["work"], remove: ["inbox"], observed: ["m1": ["inbox", "unread"]])
        XCTAssertEqual(change.apply(to: ["inbox", "unread"], of: "m1"), ["unread", "work"])
        XCTAssertEqual(change.apply(to: ["inbox"], of: "other"), ["inbox"])
    }

    func testActionEffects() {
        XCTAssertEqual(OfflineJournal.effect(path: ["actions", "archive"], add: [], remove: []).remove, ["inbox"])
        XCTAssertEqual(OfflineJournal.effect(path: ["actions", "mark_read"], add: [], remove: []).remove, ["unread"])
        XCTAssertEqual(OfflineJournal.effect(path: ["actions", "trash"], add: [], remove: []).add, ["trash"])
        let tags = OfflineJournal.effect(path: ["tags"], add: ["a"], remove: ["b"])
        XCTAssertEqual(tags.add, ["a"])
        XCTAssertEqual(tags.remove, ["b"])
    }

    func testNoConflictWhenTheServerDidNotMove() {
        let change = entry(remove: ["inbox"], observed: ["m1": ["inbox"]])
        XCTAssertTrue(OfflineJournal.detect(change, current: ["m1": ["inbox"]]).isEmpty)
    }

    func testNoConflictWhenBothMadeTheSameChange() {
        let change = entry(remove: ["inbox"], observed: ["m1": ["inbox"]])
        XCTAssertTrue(OfflineJournal.detect(change, current: ["m1": []]).isEmpty)
    }

    func testConflictOnAddedLabelTheServerRemoved() {
        // The iPhone showed "inbox" and moved the message back to it (add), while the
        // server archived it (removed "inbox") in the meantime.
        let change = entry(add: ["inbox"], observed: ["m1": ["inbox"]])
        let found = OfflineJournal.detect(change, current: ["m1": []])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.tag, "inbox")
        XCTAssertEqual(found.first?.iPhoneAdded, true)
        XCTAssertEqual(found.first?.subject, "Hello")
        XCTAssertEqual(found.first?.threadID, "t1")
    }

    func testConflictOnRemovedLabelTheServerAdded() {
        let change = entry(remove: ["flagged"], observed: ["m1": []])
        let found = OfflineJournal.detect(change, current: ["m1": ["flagged"]])
        XCTAssertEqual(found.map(\.tag), ["flagged"])
        XCTAssertEqual(found.first?.iPhoneAdded, false)
    }

    func testUnknownMessagesAreSkipped() {
        let change = entry(remove: ["inbox"], observed: ["m1": ["inbox"]])
        XCTAssertTrue(OfflineJournal.detect(change, current: [:]).isEmpty)
    }

    func testDeliveryFailuresAreClassifiedByStatusAndCode() {
        XCTAssertEqual(OfflineJournal.classify(URLError(.notConnectedToInternet)).kind, "retry")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 503)).kind, "retry")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 409)).kind, "retry")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 409, code: "mail_sync_running")).kind, "retry")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 409, code: "operation_incomplete")).kind, "unconfirmed")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 409, code: "operation_reused")).kind, "rejected")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 404)).kind, "rejected")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 422)).kind, "rejected-stop")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", status: 403)).kind, "retry")
        XCTAssertEqual(OfflineJournal.classify(MailError("x", expired: true, status: 401)).kind, "expired")
    }

    func testOnlyRequestsThatNeverLeftAreKept() {
        XCTAssertTrue(OfflineJournal.isUnsent(URLError(.notConnectedToInternet)))
        XCTAssertTrue(OfflineJournal.isUnsent(URLError(.cannotConnectToHost)))
        XCTAssertFalse(OfflineJournal.isUnsent(URLError(.timedOut)))
        XCTAssertFalse(OfflineJournal.isUnsent(URLError(.networkConnectionLost)))
        XCTAssertFalse(OfflineJournal.isUnsent(MailError("x", status: 500)))
    }
}
