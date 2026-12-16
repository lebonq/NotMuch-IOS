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
        XCTAssertEqual(OfflineJournal.effect(path: ["actions", "archive"], add: [], remove: []).remove, ["inbox", "unread"])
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

    func testCancellationAndUnsentErrorsDoNotCountAsDeliveries() {
        XCTAssertTrue(OfflineJournal.wasNotSent(CancellationError()))
        XCTAssertTrue(OfflineJournal.wasNotSent(URLError(.cancelled)))
        XCTAssertTrue(OfflineJournal.wasNotSent(URLError(.cannotFindHost)))
        XCTAssertFalse(OfflineJournal.wasNotSent(URLError(.timedOut)))
        XCTAssertFalse(OfflineJournal.wasNotSent(URLError(.networkConnectionLost)))
        XCTAssertFalse(OfflineJournal.wasNotSent(MailError("x", status: 503)))
    }

    // MARK: Storage

    private func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "journal-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private let origin = URL(string: "https://mail.example.test")!

    @MainActor func testSavedEditsSurviveRebinding() throws {
        let directory = temporaryDirectory()
        let journal = OfflineJournal(directory: directory)
        journal.bind(origin: origin)
        journal.setFeatures(["logical_replay"])
        try journal.record(path: ["tags"], ids: ["m1"], add: ["a"], summaries: [], label: "Labels")
        XCTAssertNil(journal.storageProblem)

        let reloaded = OfflineJournal(directory: directory)
        reloaded.bind(origin: origin)
        XCTAssertEqual(reloaded.entries.map(\.ids), [["m1"]])
        XCTAssertNil(reloaded.storageProblem)
    }

    @MainActor func testMissingFileIsAnEmptyJournalWithoutProblem() {
        let journal = OfflineJournal(directory: temporaryDirectory())
        journal.bind(origin: origin)
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertNil(journal.storageProblem)
    }

    @MainActor func testCorruptFileIsMovedAsideAndNotOverwritten() throws {
        let directory = temporaryDirectory()
        let seed = OfflineJournal(directory: directory)
        seed.bind(origin: origin)
        seed.setFeatures(["logical_replay"])
        let file = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let garbage = Data("{ not json".utf8)
        try garbage.write(to: file)

        let journal = OfflineJournal(directory: directory)
        journal.bind(origin: origin)
        XCTAssertNotNil(journal.storageProblem)
        journal.setFeatures(["logical_replay"])  // forces a save of the fresh journal

        let names = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let aside = try XCTUnwrap(names.first { $0.lastPathComponent.contains(".corrupt-") })
        XCTAssertEqual(try Data(contentsOf: aside), garbage)
        XCTAssertTrue(names.contains(file))
        XCTAssertNotEqual(try Data(contentsOf: file), garbage)
    }

    @MainActor func testWriteFailureIsPublishedAndClearedByNextSave() throws {
        let directory = temporaryDirectory()
        let journal = OfflineJournal(directory: directory)
        journal.bind(origin: origin)
        // A file where the directory should be makes the write fail.
        try Data().write(to: directory)
        journal.setFeatures(["logical_replay"])
        XCTAssertNotNil(journal.storageProblem)
        try FileManager.default.removeItem(at: directory)
        journal.setFeatures(["logical_replay", "label_history"])
        XCTAssertNil(journal.storageProblem)
    }

    // MARK: Replay (against a stub transport)

    /// A server the journal can talk to without a network. Calls are recorded; what a
    /// delivery does is set per test and runs on the main actor, where the journal lives.
    private final class StubTransport: JournalTransport, @unchecked Sendable {
        let origin: URL
        var loginName = "alice"
        var loginFails = false
        var onDeliver: @MainActor (JournalEntry) async throws -> Void = { _ in }
        private let lock = NSLock()
        private var ids: [String] = []

        init(origin: URL) { self.origin = origin }

        var delivered: [String] { lock.withLock { ids } }

        func login() async throws -> String {
            if loginFails { throw URLError(.notConnectedToInternet) }
            return loginName
        }

        func plan(for entry: JournalEntry, history: Bool, own: Set<String>) async throws -> JournalPlan {
            var checked = entry
            checked.resolved = true
            return JournalPlan(entries: [checked], kept: [])
        }

        func deliver(_ entry: JournalEntry) async throws -> MutationResult {
            lock.withLock { ids.append(entry.id) }
            try await onDeliver(entry)
            let updates = entry.ids.map { #"{"id":"\#($0)","errors":[]}"# }.joined(separator: ",")
            return try MailServer.decode(MutationResult.self, from: Data(#"{"updates":[\#(updates)]}"#.utf8))
        }
    }

    @MainActor private func journalWithEdits(_ names: [String], directory: URL? = nil) throws -> OfflineJournal {
        let journal = OfflineJournal(directory: directory ?? temporaryDirectory())
        journal.bind(origin: origin)
        journal.setFeatures(["logical_replay"])
        for name in names {
            try journal.record(path: ["tags"], ids: [name], add: ["a"], summaries: [], label: "Labels")
        }
        return journal
    }

    @MainActor func testReplaySendsInOrderAndClearsDeliveredEntries() async throws {
        let journal = try journalWithEdits(["m1", "m2"])
        let ids = journal.entries.map(\.id)
        let stub = StubTransport(origin: origin)
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(stub.delivered, ids)
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertEqual(journal.delivered, 1)
    }

    @MainActor func testCancelledDeliveryIsNotCountedAndKeepsTheEntry() async throws {
        let journal = try journalWithEdits(["m1", "m2"])
        let stub = StubTransport(origin: origin)
        stub.onDeliver = { _ in throw CancellationError() }
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(stub.delivered.count, 1, "replay stops at the first open outcome")
        XCTAssertEqual(journal.entries.map(\.state), [.pending, .pending])
        XCTAssertEqual(journal.entries.map(\.attempts), [0, 0])
    }

    @MainActor func testUnsentErrorIsNotCountedButTimeoutIs() async throws {
        let journal = try journalWithEdits(["m1"])
        let stub = StubTransport(origin: origin)
        stub.onDeliver = { _ in throw URLError(.notConnectedToInternet) }
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(journal.entries.first?.attempts, 0)

        stub.onDeliver = { _ in throw URLError(.timedOut) }
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(journal.entries.first?.attempts, 1, "the request may have been applied")
        XCTAssertEqual(journal.entries.first?.state, .pending)
    }

    @MainActor func testEntryDiscardedWhileItsDeliveryIsInFlight() async throws {
        let journal = try journalWithEdits(["m1", "m2", "m3"])
        let ids = journal.entries.map(\.id)
        let stub = StubTransport(origin: origin)
        stub.onDeliver = { entry in
            // While the first is on the wire the user drops the first (already sent) and
            // the last (never sent).
            if entry.id == ids[0] {
                journal.discard(journal.entries[2])
                journal.discard(journal.entries[0])
            }
        }
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(stub.delivered, [ids[0], ids[1]], "the discarded, unsent entry is never sent")
        XCTAssertTrue(journal.entries.isEmpty)
    }

    @MainActor func testRebindingToAnotherServerMidReplayLeavesBothJournalsAlone() async throws {
        let directory = temporaryDirectory()
        let journal = try journalWithEdits(["m1", "m2"], directory: directory)
        let ids = journal.entries.map(\.id)
        let other = URL(string: "https://other.example.test")!
        let stub = StubTransport(origin: origin)
        stub.onDeliver = { _ in journal.bind(origin: other) }
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(stub.delivered, [ids[0]], "nothing more is sent to the old server")
        XCTAssertTrue(journal.entries.isEmpty, "the other server's journal is untouched")

        journal.bind(origin: origin)
        // The first was on the wire when the journal moved: kept, counted as tried.
        XCTAssertEqual(journal.entries.map(\.id), ids)
        XCTAssertEqual(journal.entries.map(\.attempts), [1, 0])
        XCTAssertEqual(journal.entries.map(\.state), [.pending, .pending])
    }

    // MARK: Login

    @MainActor func testFirstContactRecordsTheLoginAndItSurvivesReload() async throws {
        let directory = temporaryDirectory()
        let journal = try journalWithEdits([], directory: directory)
        let stub = StubTransport(origin: origin)
        let safe = try await journal.verifyIdentity(server: stub)
        XCTAssertTrue(safe)
        XCTAssertEqual(journal.recordedLogin, "alice")

        let reloaded = OfflineJournal(directory: directory)
        reloaded.bind(origin: origin)
        XCTAssertEqual(reloaded.recordedLogin, "alice")
    }

    @MainActor func testEditsOfAnotherLoginAreHeldNotReplayedNotShownAndNotLost() async throws {
        let journal = try journalWithEdits(["m1"])
        let stub = StubTransport(origin: origin)
        _ = try await journal.verifyIdentity(server: stub)  // recorded as alice

        stub.loginName = "bob"
        let summary = MailSummary(
            id: "m1", threadId: "t", subject: "s", sender: "x@y", senderName: "X",
            date: nil, tags: [], snippet: nil
        )
        XCTAssertEqual(journal.overlay(summary).tags, ["a"], "alice's edit shows for alice")
        await journal.replay(server: stub, force: true)
        XCTAssertTrue(stub.delivered.isEmpty)
        XCTAssertEqual(journal.identityConflict, .init(recorded: "alice", current: "bob"))
        XCTAssertEqual(journal.entries.count, 1)
        XCTAssertEqual(journal.overlay(summary).tags, [], "not shown on bob's mailbox")
        XCTAssertThrowsError(try journal.record(path: ["tags"], ids: ["m2"], add: ["b"], summaries: [], label: "Labels"))

        // Keeping them hands them to the paired login and sends them.
        journal.adoptForCurrentLogin()
        XCTAssertNil(journal.identityConflict)
        await journal.replay(server: stub, force: true)
        XCTAssertEqual(stub.delivered.count, 1)
        XCTAssertEqual(journal.recordedLogin, "bob")
    }

    @MainActor func testDiscardingAllEditsOfAnotherLoginSettlesTheConflict() async throws {
        let journal = try journalWithEdits(["m1"])
        let stub = StubTransport(origin: origin)
        _ = try await journal.verifyIdentity(server: stub)
        stub.loginName = "bob"
        await journal.replay(server: stub, force: true)
        XCTAssertNotNil(journal.identityConflict)
        journal.discardAll()
        XCTAssertNil(journal.identityConflict)
        XCTAssertEqual(journal.recordedLogin, "bob")
    }

    @MainActor func testNothingIsSentWhileTheLoginCannotBeChecked() async throws {
        let journal = try journalWithEdits(["m1"])
        let stub = StubTransport(origin: origin)
        stub.loginFails = true
        await journal.replay(server: stub, force: true)
        XCTAssertTrue(stub.delivered.isEmpty)
        XCTAssertEqual(journal.entries.count, 1)
    }

    @MainActor func testAnotherLoginWithNothingWaitingIsSimplyAdopted() async throws {
        let journal = try journalWithEdits([])
        let stub = StubTransport(origin: origin)
        _ = try await journal.verifyIdentity(server: stub)
        stub.loginName = "bob"
        let safe = try await journal.verifyIdentity(server: stub)
        XCTAssertTrue(safe)
        XCTAssertEqual(journal.recordedLogin, "bob")
        XCTAssertNil(journal.identityConflict)
    }
}
