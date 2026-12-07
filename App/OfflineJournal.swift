import CryptoKit
import Foundation

/// One label change or mail action made while the server could not be reached.
///
/// The operation ID is fixed when the change is recorded and sent as `Idempotency-Key`
/// on every delivery, so a delivery whose answer was lost is safe to send again: the
/// server returns its stored result (`logical_replay` is idempotent).
struct JournalEntry: Codable, Identifiable, Equatable {
    enum State: String, Codable { case pending, rejected, unconfirmed }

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

    var isAction: Bool { path.first == "actions" }

    /// Tags after this change, order kept.
    func apply(to tags: [String], of id: String) -> [String] {
        guard ids.contains(id) else { return tags }
        var result = tags.filter { !remove.contains($0) }
        for tag in add where !result.contains(tag) { result.append(tag) }
        return result
    }
}

/// A label the iPhone set while the server changed it too. The iPhone's change was
/// applied (it is replayed over the server's); the user may restore the server's.
struct JournalConflict: Codable, Identifiable, Equatable {
    let id: String
    let messageID: String
    let threadID: String
    let subject: String
    let tag: String
    /// The iPhone added the label (true) or removed it (false).
    let iPhoneAdded: Bool
    /// When the iPhone change was made.
    let changedAt: Date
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

    private var origin: URL?
    private var lastAttempt: Date?

    private struct Document: Codable {
        var entries: [JournalEntry] = []
        var conflicts: [JournalConflict] = []
        var logicalReplay: Bool?
    }

    /// Loads the journal of a server; changes of other servers are never touched.
    func bind(origin: URL) {
        guard origin != self.origin else { return }
        self.origin = origin
        let document = (try? Data(contentsOf: file(origin))).flatMap { try? JSONDecoder().decode(Document.self, from: $0) } ?? Document()
        entries = document.entries
        conflicts = document.conflicts
        logicalReplay = document.logicalReplay
    }

    func setLogicalReplay(_ supported: Bool) {
        guard logicalReplay != supported else { return }
        logicalReplay = supported
        save()
    }

    var waiting: [JournalEntry] { entries.filter { $0.state == .pending } }
    var needsAttention: [JournalEntry] { entries.filter { $0.state != .pending } }
    /// Offline changes can be recorded: the server is known to take logical replays.
    var available: Bool { origin != nil && logicalReplay == true }

    // MARK: Recording

    /// Records a change made without the server. `summaries` are the messages as shown.
    func record(path: [String], ids: [String], add: [String] = [], remove: [String] = [],
                summaries: [MailSummary], label: String) throws {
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
                id: UUID().uuidString.lowercased(), path: path, ids: chunk,
                add: effect.add, remove: effect.remove,
                observed: observed, threads: threads, subjects: subjects,
                label: label, createdAt: Date()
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
        case .archive: return ([], ["inbox"])
        case .junk: return (["junk"], ["inbox"])
        case .trash: return (["trash"], ["inbox"])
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
    private var waitingOrSent: [JournalEntry] { entries.filter { $0.state == .pending } }

    // MARK: Review

    func discard(_ entry: JournalEntry) {
        entries.removeAll { $0.id == entry.id }
        save()
    }

    /// Sends a rejected or set-aside change again, under a new operation ID, in its place.
    func retry(_ entry: JournalEntry) {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return }
        entries[index].id = UUID().uuidString.lowercased()
        entries[index].state = .pending
        entries[index].attempts = 0
        entries[index].error = nil
        save()
    }

    func dismiss(_ conflict: JournalConflict) {
        conflicts.removeAll { $0.id == conflict.id }
        save()
    }

    func dismissAllConflicts() {
        conflicts = []
        save()
    }

    /// Puts the server's version of a conflicting label back, as a new change.
    func restoreServerVersion(_ conflict: JournalConflict) throws {
        // No observed labels: restoring is itself never reported as a conflict.
        try record(
            path: ["tags"], ids: [conflict.messageID],
            add: conflict.iPhoneAdded ? [] : [conflict.tag], remove: conflict.iPhoneAdded ? [conflict.tag] : [],
            summaries: [], label: "Restore server label"
        )
        dismiss(conflict)
    }

    // MARK: Replay

    /// Sends waiting changes in order. Stops at the first answer that leaves the outcome
    /// open (no connection, server busy), keeping the entry with the same operation ID.
    func replay(server: MailServer, onSessionExpired: ((MailError) -> Void)? = nil, force: Bool = false) async {
        guard !replaying, logicalReplay == true, server.origin == origin, !waiting.isEmpty else { return }
        // Automatic triggers come in bursts (network, foreground, new mail): space them out.
        if !force, let lastAttempt, Date().timeIntervalSince(lastAttempt) < 5 { return }
        replaying = true
        lastAttempt = Date()
        defer { replaying = false }
        var sent = false
        defer { if sent { delivered += 1 } }
        queue: while let index = entries.firstIndex(where: { $0.state == .pending }) {
            let entry = entries[index]
            // Read the server's labels first: they are what this change may replace.
            let found = try? await Self.conflicts(for: entry, server: server)
            entries[index].attempts += 1
            save()
            let outcome: Outcome
            do {
                let result = try await Self.send(entry, server: server)
                sent = true
                let errors = result.updates.flatMap(\.errors)
                if errors.isEmpty {
                    entries.removeAll { $0.id == entry.id }
                    conflicts += found ?? []
                    save()
                    continue queue
                }
                outcome = .rejected(errors.joined(separator: "\n"), stop: false)
            } catch {
                outcome = Self.classify(error)
            }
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

    nonisolated private static func send(_ entry: JournalEntry, server: MailServer) async throws -> MutationResult {
        var body: [String: Any] = ["ids": entry.ids, "logical_replay": true]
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

    /// Labels the server changed since the iPhone saw them, which this entry changes the
    /// other way. Read before sending, so the server state is the one being replaced.
    nonisolated static func conflicts(for entry: JournalEntry, server: MailServer) async throws -> [JournalConflict] {
        var current: [String: [String]] = [:]
        for chunk in stride(from: 0, to: entry.ids.count, by: 20).map({ Array(entry.ids[$0..<min($0 + 20, entry.ids.count)]) }) {
            var scope = SearchScope()
            scope.query = chunk.map { "id:\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: " or ")
            scope.threaded = false
            let snapshot = try await server.search(scope, page: 0, size: 100)
            for message in snapshot.page.messages { current[message.id] = message.tags }
        }
        return detect(entry, current: current)
    }

    /// Pure part of conflict detection, for tests.
    nonisolated static func detect(_ entry: JournalEntry, current: [String: [String]]) -> [JournalConflict] {
        var found: [JournalConflict] = []
        for id in entry.ids {
            guard let observed = entry.observed[id], let now = current[id] else { continue }
            let changes = entry.add.map { ($0, true) } + entry.remove.map { ($0, false) }
            for (tag, wanted) in changes {
                let saw = observed.contains(tag)
                let has = now.contains(tag)
                // The server moved this label since the iPhone saw it, and not to what the iPhone wants.
                guard saw != has, has != wanted else { continue }
                found.append(JournalConflict(
                    id: UUID().uuidString, messageID: id, threadID: entry.threads[id] ?? "",
                    subject: entry.subjects[id] ?? "", tag: tag, iPhoneAdded: wanted, changedAt: entry.createdAt
                ))
            }
        }
        return found
    }

    // MARK: Storage

    private func save() {
        guard let origin else { return }
        let url = file(origin)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Document(entries: entries, conflicts: conflicts, logicalReplay: logicalReplay))
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Kept in memory; the next save tries again.
        }
    }

    /// Application Support, not Caches: iOS never purges it, and clearing offline mail
    /// does not touch waiting changes.
    private func file(_ origin: URL) -> URL {
        let name = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: "NotMuchJournal").appending(path: name + ".json")
    }
}
