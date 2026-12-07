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

    private func conflicts(_ change: JournalEntry, current: [String: [String]]) -> [JournalConflict] {
        let plan = OfflineJournal.plan(change, current: current, timeline: nil, own: [])
        return plan.kept + plan.entries.flatMap { $0.found ?? [] }
    }

    /// iPhone clock 1000 s behind the server: times below are on the iPhone's clock.
    private func timeline(_ changes: [String: [(Int64, [String], String?)]], since: Int64 = 0) -> JournalTimeline {
        let offset: Int64 = 1_000_000
        return JournalTimeline(
            report: LabelHistoryReport(
                complete: true, since: since * 1000 + offset, now: 0,
                messages: changes.map { id, list in
                    LabelHistoryReport.Item(id: id, changes: list.map { .init(at: $0.0 * 1000 + offset, tags: $0.1, op: $0.2) })
                }
            ),
            offset: offset
        )
    }

    /// Seen at t=100 s, changed on the iPhone at t=200 s.
    private func timed(add: [String] = [], remove: [String] = [], observed: [String: [String]]) -> JournalEntry {
        var change = entry(add: add, remove: remove, observed: observed)
        change = JournalEntry(
            id: change.id, path: change.path, ids: change.ids, add: add, remove: remove,
            observed: observed, threads: change.threads, subjects: change.subjects,
            label: change.label, createdAt: Date(timeIntervalSince1970: 200),
            observedAt: Date(timeIntervalSince1970: 100)
        )
        return change
    }

    func testServerChangeAfterTheIPhoneOneWins() {
        // Seen flagged; unflagged on the iPhone at 200; the desktop flagged it again at 300
        // after unflagging at 150 (a round trip a plain comparison can't see).
        let change = timed(remove: ["flagged"], observed: ["m1": ["flagged"], "m2": ["flagged"]])
        let history = timeline([
            "m1": [(50, ["flagged"], nil), (150, [], nil), (300, ["flagged"], nil)],
        ])
        let plan = OfflineJournal.plan(change, current: ["m1": ["flagged"], "m2": ["flagged"]], timeline: history, own: [])
        XCTAssertEqual(plan.kept.count, 1)
        XCTAssertEqual(plan.kept.first?.messageID, "m1")
        XCTAssertEqual(plan.kept.first?.keptServer, true)
        XCTAssertEqual(plan.kept.first?.serverChangedAt, Date(timeIntervalSince1970: 300))
        // Only m2 is still sent, in a new request that is never checked again.
        XCTAssertEqual(plan.entries.count, 1)
        XCTAssertEqual(plan.entries.first?.ids, ["m2"])
        XCTAssertEqual(plan.entries.first?.remove, ["flagged"])
        XCTAssertEqual(plan.entries.first?.path, ["tags"])
        XCTAssertNotEqual(plan.entries.first?.id, change.id)
        XCTAssertEqual(plan.entries.first?.resolved, true)
    }

    func testIPhoneChangeAfterTheServerOneWins() {
        let change = timed(remove: ["flagged"], observed: ["m1": []])
        let history = timeline(["m1": [(50, [], nil), (150, ["flagged"], nil)]])
        let plan = OfflineJournal.plan(change, current: ["m1": ["flagged"]], timeline: history, own: [])
        XCTAssertTrue(plan.kept.isEmpty)
        XCTAssertEqual(plan.entries.map(\.id), ["op"], "the same request, unchanged")
        XCTAssertEqual(plan.entries.first?.found?.first?.keptServer, false)
        XCTAssertEqual(plan.entries.first?.found?.first?.tag, "flagged")
    }

    func testOwnDeliveriesAreNotConflicts() {
        let change = timed(add: ["work"], observed: ["m1": []])
        let history = timeline(["m1": [(250, ["work"], "earlier-op"), (260, [], "later-op")]])
        let plan = OfflineJournal.plan(change, current: ["m1": []], timeline: history, own: ["earlier-op", "later-op"])
        XCTAssertTrue(plan.kept.isEmpty)
        XCTAssertNil(plan.entries.first?.found)
    }

    func testIncompleteHistoryFallsBackToTheIPhone() {
        let change = timed(remove: ["flagged"], observed: ["m1": []])
        // Coverage starts at 120, after the iPhone last saw the labels.
        let history = timeline(["m1": [(300, ["flagged"], nil)]], since: 120)
        let plan = OfflineJournal.plan(change, current: ["m1": ["flagged"]], timeline: history, own: [])
        XCTAssertTrue(plan.kept.isEmpty)
        XCTAssertEqual(plan.entries.first?.found?.first?.keptServer, false)
    }

    func testEveryLabelKeptByTheServerSendsNothing() {
        let change = timed(add: ["inbox"], observed: ["m1": ["inbox"]])
        let history = timeline(["m1": [(250, [], nil)]])
        let plan = OfflineJournal.plan(change, current: ["m1": []], timeline: history, own: [])
        XCTAssertTrue(plan.entries.isEmpty)
        XCTAssertEqual(plan.kept.map(\.tag), ["inbox"])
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
        XCTAssertTrue(conflicts(change, current: ["m1": ["inbox"]]).isEmpty)
    }

    func testNoConflictWhenBothMadeTheSameChange() {
        let change = entry(remove: ["inbox"], observed: ["m1": ["inbox"]])
        XCTAssertTrue(conflicts(change, current: ["m1": []]).isEmpty)
    }

    func testConflictOnAddedLabelTheServerRemoved() {
        // The iPhone showed "inbox" and moved the message back to it (add), while the
        // server archived it (removed "inbox") in the meantime.
        let change = entry(add: ["inbox"], observed: ["m1": ["inbox"]])
        let found = conflicts(change, current: ["m1": []])
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.tag, "inbox")
        XCTAssertEqual(found.first?.iPhoneAdded, true)
        XCTAssertEqual(found.first?.subject, "Hello")
        XCTAssertEqual(found.first?.threadID, "t1")
    }

    func testConflictOnRemovedLabelTheServerAdded() {
        let change = entry(remove: ["flagged"], observed: ["m1": []])
        let found = conflicts(change, current: ["m1": ["flagged"]])
        XCTAssertEqual(found.map(\.tag), ["flagged"])
        XCTAssertEqual(found.first?.iPhoneAdded, false)
    }

    func testUnknownMessagesAreSkipped() {
        let change = entry(remove: ["inbox"], observed: ["m1": ["inbox"]])
        XCTAssertTrue(conflicts(change, current: [:]).isEmpty)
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
