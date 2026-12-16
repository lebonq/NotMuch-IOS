import CryptoKit
import Foundation

/// One label change or mail action made while the server could not be reached.
///
/// The operation ID is fixed when the change is recorded and sent as `Idempotency-Key`
/// on every delivery, so a delivery whose answer was lost is safe to send again: the
/// server returns its stored result (`logical_replay` is idempotent).
struct JournalEntry: Codable, Identifiable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case pending, rejected, unconfirmed }

    var id: String
    /// `["tags"]` or `["actions", name]`.
    let path: [String]
    let ids: [String]
    /// Labels the change adds and removes (for an action, the expected effect, used to
    /// show it before the server applies it).
    let add: [String]
    let remove: [String]
    /// Labels each message showed when the change was made, to detect conflicts.
    let observed: [String: [String]]
    let threads: [String: String]
    let subjects: [String: String]
    /// What the user did ("Archive", "Labels"…).
    let label: String
    let createdAt: Date
    var state: State = .pending
    /// Deliveries started. Above zero, the server may have applied it.
    var attempts = 0
    var error: String?
    /// When the iPhone last had the server's labels, so later server changes are known.
    var observedAt: Date? = nil
    var store: String? = nil
    /// Checked against the server before its first delivery; never changed after.
    var resolved: Bool? = nil
    /// Conflicts where this change wins, reported once it is delivered.
    var found: [JournalConflict]? = nil

    var isAction: Bool { path.first == "actions" }

    /// Tags after this change, order kept.
    func apply(to tags: [String], of id: String) -> [String] {
        guard ids.contains(id) else { return tags }
        var result = tags.filter { !remove.contains($0) }
        for tag in add where !result.contains(tag) { result.append(tag) }
        return result
    }
}

/// A label the iPhone set while the server changed it too. The more recent change wins
/// when the server can tell when it changed the label; otherwise the iPhone's. The user
/// may switch to the other version.
struct JournalConflict: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let messageID: String
    let threadID: String
    let subject: String
    let tag: String
    /// The iPhone added the label (true) or removed it (false).
    let iPhoneAdded: Bool
    /// When the iPhone change was made.
    let changedAt: Date
    /// The server changed the label later, so its version was kept.
    var serverWon: Bool? = nil
    /// When the server changed it, if known.
    var serverChangedAt: Date? = nil

    var keptServer: Bool { serverWon == true }
}

/// `POST tags/history`: the labels of messages over time, from the server's record.
struct LabelHistoryReport: Decodable {
    struct Change: Decodable {
        let at: Int64
        let tags: [String]
        let op: String?
    }
    struct Item: Decodable {
        let id: String
        let changes: [Change]
    }
    /// The record covers everything after the requested time.
    let complete: Bool
    /// Time (ms, server clock) from which the record is complete.
    let since: Int64
    /// Server clock when it answered (ms).
    let now: Int64
    let messages: [Item]
}

/// The server's label history, on the iPhone's clock.
struct JournalTimeline {
    let report: LabelHistoryReport
    /// Server clock minus iPhone clock, in ms.
    let offset: Int64

    func serverTime(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970 * 1000) + offset }
    func localDate(_ at: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(at - offset) / 1000) }
}

/// What a waiting change becomes after checking the server's labels.
struct JournalPlan: Equatable {
    /// Requests to send instead (the same one when nothing changes; none when the server
    /// keeps every label).
    var entries: [JournalEntry]
    /// Conflicts the server won, reported now.
    var kept: [JournalConflict]
}

/// What the journal needs from the server. `MailServer` is the real one; tests supply
/// their own so `OfflineJournal.replay` can be driven without a network.
protocol JournalTransport: Sendable {
    var origin: URL { get }
    /// Sends one change (with its fixed operation ID) and returns the server's answer.
    func deliver(_ entry: JournalEntry) async throws -> MutationResult
    /// The login the server knows this session by (`GET session`).
    func login() async throws -> String
    /// Checks a change against the server's current labels before its first delivery.
    func plan(for entry: JournalEntry, history: Bool, own: Set<String>) async throws -> JournalPlan
}

extension MailServer: JournalTransport {
    func deliver(_ entry: JournalEntry) async throws -> MutationResult {
        try await OfflineJournal.send(entry, server: self)
    }

    func login() async throws -> String {
        struct Session: Decodable { let login: String }
        let session: Session = try await get(["session"])
        return session.login
    }

    func plan(for entry: JournalEntry, history: Bool, own: Set<String>) async throws -> JournalPlan {
        try await OfflineJournal.plan(for: entry, server: self, history: history, own: own)
    }
}

/// Changes made offline, kept on this iPhone per server origin (user data, not cache)
/// and replayed in order once the server answers.
@MainActor
final class OfflineJournal: ObservableObject {
    static let shared = OfflineJournal()
    /// Failed deliveries before an entry is set aside for the user.
    nonisolated static let maxAttempts = 5

    @Published private(set) var entries: [JournalEntry] = []
    @Published private(set) var conflicts: [JournalConflict] = []
    @Published private(set) var replaying = false
    /// Changes when a replay delivered something, so views reload from the server.
    @Published private(set) var delivered = 0
    /// The server's last known `logical_replay` capability; nil until checked.
    @Published private(set) var logicalReplay: Bool?
    /// The server keeps timed label history (`label_history`), so the latest change wins.
    private(set) var labelHistory: Bool?
    /// Last time the server answered with mail: labels shown were current then.
    private(set) var lastContact: Date?
    /// Operation IDs this iPhone delivered recently: the server's history shows them as
    /// changes, which are not conflicts.
    private var ownOperations: [String] = []

    /// The journal file could not be read or written: edits may exist only in memory, or
    /// an unreadable file was set aside. Shown with the offline changes; nil when fine.
    @Published private(set) var storageProblem: String?

    /// The login the waiting changes were made under; nil until a server has confirmed it
    /// (journals written before this existed have none).
    @Published private(set) var recordedLogin: String?
    /// Waiting changes belong to another login than the paired one (the iPhone was paired
    /// again as someone else). Nothing is sent or shown on the mail list until the user
    /// decides: keep them for this login, or discard them.
    @Published private(set) var identityConflict: IdentityConflict?

    struct IdentityConflict: Equatable {
        let recorded: String
        let current: String
    }

    private var origin: URL?
    private var lastAttempt: Date?
    /// Where journals are kept; injectable for tests.
    private let directory: URL
    /// The file of the bound origin exists but could not be loaded and could not be moved
    /// aside, so saving would overwrite waiting edits.
    private var overwriteBlocked = false

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "NotMuchJournal")) {
        self.directory = directory
    }

    private struct Document: Codable {
        var entries: [JournalEntry] = []
        var conflicts: [JournalConflict] = []
        var logicalReplay: Bool?
        var labelHistory: Bool?
        var lastContact: Date?
        var ownOperations: [String]?
        var login: String?
    }

    /// Loads the journal of a server; changes of other servers are never touched.
    func bind(origin: URL) {
        guard origin != self.origin else { return }
        self.origin = origin
        let document = load(file(origin))
        entries = document.entries
        conflicts = document.conflicts
        logicalReplay = document.logicalReplay
        labelHistory = document.labelHistory
        lastContact = document.lastContact
        ownOperations = document.ownOperations ?? []
        recordedLogin = document.login
        identityConflict = nil
    }

    /// Reads a journal file. A missing file is an empty journal; an unreadable one is moved
    /// aside before anything can overwrite it, and the problem is published.
    private func load(_ url: URL) -> Document {
        overwriteBlocked = false
        storageProblem = nil
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            let cocoa = error as NSError
            let missing = cocoa.domain == NSCocoaErrorDomain
                && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(cocoa.code)
            if !missing {
                overwriteBlocked = true
                storageProblem = "Offline changes could not be read from this iPhone (\(error.localizedDescription)). They are left untouched; new changes are not saved."
            }
            return Document()
        }
        do {
            return try JSONDecoder().decode(Document.self, from: data)
        } catch {
            let stamp = Int(Date().timeIntervalSince1970 * 1000)
            let aside = url.deletingLastPathComponent()
                .appending(path: url.deletingPathExtension().lastPathComponent + ".corrupt-\(stamp).json")
            do {
                try FileManager.default.moveItem(at: url, to: aside)
                storageProblem = "The saved offline changes could not be read and were set aside as \(aside.lastPathComponent). Pending edits from before may be missing."
            } catch {
                overwriteBlocked = true
                storageProblem = "The saved offline changes could not be read and could not be set aside. They are left untouched; new changes are not saved."
            }
            return Document()
        }
    }

    /// Server features from `capabilities`.
    func setFeatures(_ features: [String]) {
        let replay = features.contains("logical_replay")
        let history = features.contains("label_history")
        guard logicalReplay != replay || labelHistory != history else { return }
        logicalReplay = replay
        labelHistory = history
        save()
    }

    /// The server just answered with mail: what is shown is current as of now.
    func noteContact(_ date: Date = Date()) {
        let saved = lastContact
        guard date > (saved ?? .distantPast) else { return }
        lastContact = date
        // Saved at most once a minute; a slightly older time is only more careful.
        if saved.map({ date.timeIntervalSince($0) > 60 }) ?? true { save() }
    }

    var waiting: [JournalEntry] { entries.filter { $0.state == .pending } }
    var needsAttention: [JournalEntry] { entries.filter { $0.state != .pending } }
    /// Offline changes can be recorded: the server is known to take logical replays.
    var available: Bool { origin != nil && logicalReplay == true && identityConflict == nil }

    func noteStore(_ store: String) {
        let replaced = entries.indices.filter {
            entries[$0].state == .pending && entries[$0].store.map { $0 != store } == true
        }
        guard !replaced.isEmpty else { return }
        for index in replaced {
            entries[index].state = .rejected
            entries[index].error = "The mail store was replaced. Review this edit against the current mailbox."
        }
        save()
    }

    // MARK: Recording

    /// Records a change made without the server. `summaries` are the messages as shown.
    func record(path: [String], ids: [String], add: [String] = [], remove: [String] = [],
                summaries: [MailSummary], label: String, store: String? = nil) throws {
        if identityConflict != nil {
            throw MailError("Offline changes made under another login are waiting for review. Open Offline changes first.")
        }
        guard available else {
            throw MailError("This server can’t take changes made offline. Try again once it is reachable.")
        }
        let effect = Self.effect(path: path, add: add, remove: remove)
        let known = Dictionary(summaries.map { ($0.id, overlay($0)) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let unique = ids.filter { seen.insert($0).inserted }
        // One entry is one request the server accepts: at most 100 messages.
        for start in stride(from: 0, to: unique.count, by: 100) {
            let chunk = Array(unique[start..<min(start + 100, unique.count)])
            var observed: [String: [String]] = [:]
            var threads: [String: String] = [:]
            var subjects: [String: String] = [:]
            for id in chunk {
                observed[id] = known[id]?.tags
                threads[id] = known[id]?.threadId
                subjects[id] = known[id]?.subject
            }
            entries.append(JournalEntry(
                id: UUID().uuidString.lowercased(), path: store == nil ? path : ["tags"], ids: chunk,
                add: effect.add, remove: effect.remove,
                observed: observed, threads: threads, subjects: subjects,
                label: label, createdAt: Date(), observedAt: lastContact, store: store
            ))
        }
        save()
    }

    /// The labels an action is expected to change; the server's configuration decides.
    nonisolated static func effect(path: [String], add: [String], remove: [String]) -> (add: [String], remove: [String]) {
        guard path.first == "actions", path.count == 2, let action = MailAction(rawValue: path[1]) else {
            return (add, remove)
        }
        switch action {
        case .markRead: return ([], ["unread"])
        case .markUnread: return (["unread"], [])
        case .star: return (["flagged"], [])
        case .unstar: return ([], ["flagged"])
        case .archive: return ([], ["inbox", "unread"])
        case .junk: return (["junk"], ["inbox"])
        case .trash: return (["trash"], ["inbox", "unread"])
        }
    }

    /// Whether a failed request certainly never reached the server, so the change can be
    /// kept for later without risk of applying it twice.
    nonisolated static func isUnsent(_ error: Error) -> Bool {
        guard let failure = error as? URLError else { return false }
        switch failure.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    // MARK: Showing waiting changes

    func overlay(_ summary: MailSummary) -> MailSummary {
        let tags = waitingOrSent.reduce(summary.tags) { $1.apply(to: $0, of: summary.id) }
        guard tags != summary.tags else { return summary }
        return MailSummary(
            id: summary.id, threadId: summary.threadId, subject: summary.subject, sender: summary.sender,
            senderName: summary.senderName, date: summary.date, tags: tags, snippet: summary.snippet
        )
    }

    func overlay(_ row: MailboxRow) -> MailboxRow {
        let message = overlay(row.message)
        var unread = row.unread
        if row.count == nil || row.count == 1 {
            unread = message.tags.contains("unread")
        } else if waitingOrSent.contains(where: { entry in entry.add.contains("unread") && entry.threads.values.contains(row.message.threadId) }) {
            unread = true
        }
        guard message.tags != row.message.tags || unread != row.unread else { return row }
        return MailboxRow(id: row.id, message: message, count: row.count, unread: unread)
    }

    func overlay(_ conversation: MailConversation) -> MailConversation {
        guard !waitingOrSent.isEmpty else { return conversation }
        return MailConversation(
            id: conversation.id, subject: conversation.subject, skipped: conversation.skipped,
            messages: conversation.messages.map { $0.with(summary: overlay($0.summary)) }
        )
    }

    /// Pending changes show until the server applies them.
    /// Changes of another login are never shown on this login's mail.
    private var waitingOrSent: [JournalEntry] {
        identityConflict == nil ? entries.filter { $0.state == .pending } : []
    }

    // MARK: Review

    /// Drops every change not yet on the server, and the conflict reports.
    func discardAll() {
        entries = []
        conflicts = []
        settleIdentity()
        save()
    }

    func discard(_ entry: JournalEntry) {
        entries.removeAll { $0.id == entry.id }
        settleIdentity()
        save()
    }

    /// The user reviewed changes made under another login and keeps them for the paired
    /// one. They are sent on the next replay.
    func adoptForCurrentLogin() {
        guard let conflict = identityConflict else { return }
        recordedLogin = conflict.current
        identityConflict = nil
        save()
    }

    /// Once nothing of the other login is left there is nothing to review.
    private func settleIdentity() {
        guard let conflict = identityConflict, entries.isEmpty, conflicts.isEmpty else { return }
        recordedLogin = conflict.current
        identityConflict = nil
    }

    /// Compares the paired login with the one the waiting changes were made under.
    /// Returns whether changes may be sent. The same login, or no recorded one, is
    /// accepted (and recorded); a different login with something waiting is a conflict
    /// the user must settle, so nothing is sent and nothing is dropped.
    func verifyIdentity(server: some JournalTransport) async throws -> Bool {
        let bound = origin
        guard server.origin == bound else { return false }
        let current = try await server.login()
        guard origin == bound else { return false }
        guard let recorded = recordedLogin else {
            recordedLogin = current
            save()
            return true
        }
        if recorded == current {
            identityConflict = nil
            return true
        }
        if entries.isEmpty && conflicts.isEmpty {
            recordedLogin = current
            identityConflict = nil
            save()
            return true
        }
        identityConflict = IdentityConflict(recorded: recorded, current: current)
        return false
    }

    /// Sends a rejected or set-aside change again, under a new operation ID, in its place.
    func retry(_ entry: JournalEntry) {
        guard identityConflict == nil, let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].id = UUID().uuidString.lowercased()
        entries[index].state = .pending
        entries[index].attempts = 0
        entries[index].error = nil
        save()
    }

    func dismiss(_ conflict: JournalConflict) {
        conflicts.removeAll { $0.id == conflict.id }
        settleIdentity()
        save()
    }

    func dismissAllConflicts() {
        conflicts = []
        settleIdentity()
        save()
    }

    /// Switches a conflicting label to the version that was not kept, as a new change:
    /// the server's when the iPhone's won, the iPhone's when the server's won.
    func switchVersion(_ conflict: JournalConflict) throws {
        let add = conflict.keptServer == conflict.iPhoneAdded
        // No observed labels: this change is itself never reported as a conflict.
        try record(
            path: ["tags"], ids: [conflict.messageID],
            add: add ? [conflict.tag] : [], remove: add ? [] : [conflict.tag],
            summaries: [], label: conflict.keptServer ? "Apply my label" : "Restore server label"
        )
        dismiss(conflict)
    }

    // MARK: Replay

    /// Sends waiting changes in order. Stops at the first answer that leaves the outcome
    /// open (no connection, server busy), keeping the entry with the same operation ID.
    func replay(server: some JournalTransport, onSessionExpired: ((MailError) -> Void)? = nil, force: Bool = false) async {
        guard !replaying, logicalReplay == true, server.origin == origin, !waiting.isEmpty else { return }
        // Automatic triggers come in bursts (network, foreground, new mail): space them out.
        if !force, let lastAttempt, Date().timeIntervalSince(lastAttempt) < 5 { return }
        replaying = true
        lastAttempt = Date()
        defer { replaying = false }
        // Changes are only sent under the login they were made under.
        do {
            guard try await verifyIdentity(server: server) else { return }
        } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired?(failure) }
            return
        }
        var sent = false
        defer { if sent { delivered += 1 } }
        let bound = origin
        queue: while let index = entries.firstIndex(where: { $0.state == .pending }) {
            let entry = entries[index]
            if entry.attempts == 0, entry.resolved != true {
                // Read the server's labels first: they are what this change may replace.
                // Before the first delivery only, so the request never changes once sent.
                let own = Set(ownOperations).union(entries.map(\.id))
                let planned = try? await server.plan(for: entry, history: labelHistory == true, own: own)
                // The journal may have changed or moved to another server during the await.
                guard origin == bound else { break queue }
                if let plan = planned, let position = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries.replaceSubrange(position...position, with: plan.entries)
                    conflicts += plan.kept
                    save()
                    continue queue
                }
                if Task.isCancelled { break queue }
                guard entries.contains(where: { $0.id == entry.id }) else { continue queue }
            }
            guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { continue queue }
            entries[start].attempts += 1
            save()
            let outcome: Outcome
            do {
                let result = try await server.deliver(entry)
                guard origin == bound else { break queue }
                sent = true
                let issue = result.issue(expected: entry.ids)
                if issue == nil {
                    entries.removeAll { $0.id == entry.id }
                    conflicts += entry.found ?? []
                    ownOperations = Array((ownOperations + [entry.id]).suffix(500))
                    save()
                    continue queue
                }
                outcome = .rejected(issue ?? "The server could not apply the change.", stop: false)
            } catch {
                guard origin == bound else { break queue }
                if Self.wasNotSent(error) || Task.isCancelled {
                    // Nothing reached the server: this try does not count against the budget.
                    if let position = entries.firstIndex(where: { $0.id == entry.id }), entries[position].attempts > 0 {
                        entries[position].attempts -= 1
                        entries[position].error = Task.isCancelled ? entries[position].error : error.localizedDescription
                        save()
                    }
                    break queue
                }
                outcome = Self.classify(error)
            }
            guard origin == bound else { break queue }
            guard let position = entries.firstIndex(where: { $0.id == entry.id }) else { continue queue }
            switch outcome {
            case .expired(let failure):
                save()
                onSessionExpired?(failure)
                break queue
            case .rejected(let message, let stop):
                entries[position].state = .rejected
                entries[position].error = message
                save()
                if stop { break queue }
            case .unconfirmed(let message):
                entries[position].state = .unconfirmed
                entries[position].error = message
                save()
            case .retryLater(let message):
                // Same operation ID next time; after too many inconclusive answers, set aside.
                if entries[position].attempts >= Self.maxAttempts {
                    entries[position].state = .unconfirmed
                    entries[position].error = Self.unconfirmedText
                } else {
                    entries[position].error = message
                }
                save()
                break queue
            }
        }
    }

    nonisolated static let unconfirmedText = "The server could not confirm this change: it may or may not have been applied. Check the messages, then retry or dismiss it."

    enum Outcome {
        case expired(MailError)
        case rejected(String, stop: Bool)
        case unconfirmed(String)
        case retryLater(String)

        /// Short name, for tests.
        var kind: String {
            switch self {
            case .expired: return "expired"
            case .rejected(_, let stop): return stop ? "rejected-stop" : "rejected"
            case .unconfirmed: return "unconfirmed"
            case .retryLater: return "retry"
            }
        }
    }

    /// The delivery provably never reached the server: cancelled, or failed before a
    /// connection existed. Such a try is not counted. Errors that can happen after the
    /// request went out (timeouts, connection lost) are not listed.
    nonisolated static func wasNotSent(_ error: Error) -> Bool {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return true }
        return isUnsent(error)
    }

    /// Classifies a failed delivery by HTTP status and the server's machine code only.
    nonisolated static func classify(_ error: Error) -> Outcome {
        guard let failure = error as? MailError, let status = failure.status else {
            if let failure = error as? MailError, failure.expired { return .expired(failure) }
            return .retryLater(error.localizedDescription)
        }
        if failure.expired || status == 401 { return .expired(failure) }
        switch (status, failure.code) {
        case (409, "operation_incomplete"?):
            return .unconfirmed(unconfirmedText)
        case (409, "mail_sync_running"?), (409, nil), (403, _), (407, _), (408, _), (429, _):
            return .retryLater(failure.message)
        case (400, _), (404, _), (409, _):
            return .rejected(failure.message, stop: false)
        case (400..<500, _):
            return .rejected(failure.message, stop: true)
        default:
            return .retryLater(failure.message)
        }
    }

    nonisolated static func send(_ entry: JournalEntry, server: MailServer) async throws -> MutationResult {
        var body: [String: Any] = ["ids": entry.ids, "logical_replay": true]
        if let store = entry.store { body["store_uuid"] = store }
        if !entry.isAction {
            body["add"] = entry.add
            body["remove"] = entry.remove
        }
        var headers = MailServer.operationHeaders(entry.id)
        headers["X-Defer-During-Sync"] = "true"
        let (data, _) = try await server.request(
            entry.path, method: "POST", body: try JSONSerialization.data(withJSONObject: body), headers: headers
        )
        return try MailServer.decode(MutationResult.self, from: data)
    }

    /// Checks a change against the server's current labels (and their history, when the
    /// server keeps one) before it is first sent.
    nonisolated static func plan(for entry: JournalEntry, server: MailServer, history: Bool, own: Set<String>) async throws -> JournalPlan {
        var current: [String: [String]] = [:]
        for chunk in stride(from: 0, to: entry.ids.count, by: 20).map({ Array(entry.ids[$0..<min($0 + 20, entry.ids.count)]) }) {
            var scope = SearchScope()
            scope.query = chunk.map { "id:\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " or ")
            scope.threaded = false
            let snapshot = try await server.search(scope, page: 0, size: 100)
            if let store = entry.store, snapshot.revision.split(separator: ":").first.map(String.init) != store {
                throw MailError("The mail store was replaced. Review this edit against the current mailbox.")
            }
            for message in snapshot.page.messages { current[message.id] = message.tags }
        }
        var timeline: JournalTimeline?
        if history, let observedAt = entry.observedAt {
            // A margin for the two clocks; the answer's `now` gives the actual offset.
            let since = Int64((observedAt.timeIntervalSince1970 - 300) * 1000)
            let body = try JSONSerialization.data(withJSONObject: ["ids": entry.ids, "since": max(0, since)] as [String: Any])
            let asked = Date()
            if let answer = try? await server.request(["tags", "history"], method: "POST", body: body),
               let report = try? MailServer.decode(LabelHistoryReport.self, from: answer.0) {
                let answered = Date()
                let local = Int64((asked.timeIntervalSince1970 + answered.timeIntervalSince(asked) / 2) * 1000)
                timeline = JournalTimeline(report: report, offset: report.now - local)
            }
        }
        return plan(entry, current: current, timeline: timeline, own: own)
    }

    /// Pure part of planning, for tests. Per message and label the change targets:
    /// - the server already has what the iPhone wants: nothing to decide;
    /// - the history shows another client changed the label after the iPhone last saw it:
    ///   a conflict, won by the more recent change; a server win drops that label from
    ///   the request;
    /// - no usable history, but the label differs from what the iPhone saw: a conflict
    ///   the iPhone wins (the time of the server's change is unknown).
    nonisolated static func plan(_ entry: JournalEntry, current: [String: [String]], timeline: JournalTimeline?, own: Set<String>) -> JournalPlan {
        let observedAt = entry.observedAt.flatMap { observed in timeline.map { $0.serverTime(observed) } }
        let usable = timeline.flatMap { timeline in observedAt.map { timeline.report.since <= $0 } } ?? false
        let histories = Dictionary((timeline?.report.messages ?? []).map { ($0.id, $0.changes) }, uniquingKeysWith: { first, _ in first })
        var add: [String: [String]] = [:]
        var remove: [String: [String]] = [:]
        var kept: [JournalConflict] = []
        var deferred: [JournalConflict] = []
        for id in entry.ids {
            add[id] = entry.add
            remove[id] = entry.remove
            guard let observed = entry.observed[id], let now = current[id] else { continue }
            for (tag, wanted) in entry.add.map({ ($0, true) }) + entry.remove.map({ ($0, false) }) {
                let saw = observed.contains(tag)
                let has = now.contains(tag)
                guard has != wanted else { continue }
                var lastForeign: Int64?
                if usable, let observedAt {
                    var previous: Bool?
                    for change in histories[id] ?? [] {
                        let value = change.tags.contains(tag)
                        if change.at > observedAt, value != (previous ?? saw), !(change.op.map(own.contains) ?? false) {
                            lastForeign = change.at
                        }
                        previous = value
                    }
                }
                var conflict = JournalConflict(
                    id: UUID().uuidString, messageID: id, threadID: entry.threads[id] ?? "",
                    subject: entry.subjects[id] ?? "", tag: tag, iPhoneAdded: wanted, changedAt: entry.createdAt
                )
                if let lastForeign, let timeline {
                    conflict.serverChangedAt = timeline.localDate(lastForeign)
                    if lastForeign > timeline.serverTime(entry.createdAt) {
                        conflict.serverWon = true
                        kept.append(conflict)
                        add[id]?.removeAll { $0 == tag }
                        remove[id]?.removeAll { $0 == tag }
                    } else {
                        deferred.append(conflict)
                    }
                } else if saw != has {
                    deferred.append(conflict)
                }
            }
        }
        var resolved = entry
        resolved.resolved = true
        guard !kept.isEmpty else {
            resolved.found = deferred.isEmpty ? nil : deferred
            return JournalPlan(entries: [resolved], kept: [])
        }
        // Group the messages that still need the same labels into one request each.
        var groups: [[String]: [String]] = [:]
        var order: [[String]] = []
        for id in entry.ids {
            let added = add[id] ?? [], removed = remove[id] ?? []
            guard !added.isEmpty || !removed.isEmpty else { continue }
            let key = added + ["\u{1F}"] + removed
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(id)
        }
        let entries = order.map { key -> JournalEntry in
            let split = key.firstIndex(of: "\u{1F}") ?? key.count
            let ids = groups[key] ?? []
            var part = JournalEntry(
                id: UUID().uuidString.lowercased(), path: ["tags"], ids: ids,
                add: Array(key[..<split]), remove: Array(key[min(split + 1, key.count)...]),
                observed: entry.observed.filter { ids.contains($0.key) },
                threads: entry.threads.filter { ids.contains($0.key) },
                subjects: entry.subjects.filter { ids.contains($0.key) },
                label: entry.label, createdAt: entry.createdAt, observedAt: entry.observedAt, store: entry.store
            )
            part.resolved = true
            let found = deferred.filter { ids.contains($0.messageID) }
            part.found = found.isEmpty ? nil : found
            return part
        }
        return JournalPlan(entries: entries, kept: kept)
    }

    // MARK: Storage

    private func save() {
        guard let origin else { return }
        let url = file(origin)
        guard !overwriteBlocked else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Document(
                entries: entries, conflicts: conflicts, logicalReplay: logicalReplay,
                labelHistory: labelHistory, lastContact: lastContact, ownOperations: ownOperations,
                login: recordedLogin
            ))
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            storageProblem = nil
        } catch {
            // Kept in memory; the next save tries again.
            storageProblem = "Offline changes could not be saved on this iPhone (\(error.localizedDescription)). They are kept until the app closes; free space or unlock the iPhone."
        }
    }

    /// Application Support, not Caches: iOS never purges it, and clearing offline mail
    /// does not touch waiting changes.
    private func file(_ origin: URL) -> URL {
        let name = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appending(path: name + ".json")
    }
}
