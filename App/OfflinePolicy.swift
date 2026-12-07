import CryptoKit
import Foundation
import Network

/// What mail the iPhone keeps for offline reading. Stored per server origin.
struct OfflinePolicy: Codable, Equatable {
    enum Window: Codable, Equatable {
        case recent
        case week
        case month
        case threeMonths
        case custom(from: Date, to: Date)
    }

    static let recentEntries = ConversationCache.recentEntries
    static let recentBytes = ConversationCache.recentBytes
    static let limitChoices = [250, 500, 1000, 2000]

    var window: Window = .recent
    var includeAttachments = false
    var limitMB = 500
    /// Download attachments only on networks that are not metered (Wi-Fi, not cellular or a
    /// hotspot). Mail itself syncs on any network.
    var attachmentsWifiOnly = true

    init() {}

    private enum CodingKeys: String, CodingKey { case window, includeAttachments, limitMB, attachmentsWifiOnly }

    /// Settings saved by older versions lack newer keys; they keep their defaults.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        window = try values.decodeIfPresent(Window.self, forKey: .window) ?? .recent
        includeAttachments = try values.decodeIfPresent(Bool.self, forKey: .includeAttachments) ?? false
        limitMB = try values.decodeIfPresent(Int.self, forKey: .limitMB) ?? 500
        attachmentsWifiOnly = try values.decodeIfPresent(Bool.self, forKey: .attachmentsWifiOnly) ?? true
    }

    /// A notmuch query for the window, or nil when only the recently opened conversations are kept.
    func query(now: Date, calendar: Calendar = .current) -> String? {
        switch window {
        case .recent:
            return nil
        case .week:
            return since(calendar.date(byAdding: .day, value: -7, to: now) ?? now, calendar)
        case .month:
            return since(calendar.date(byAdding: .month, value: -1, to: now) ?? now, calendar)
        case .threeMonths:
            return since(calendar.date(byAdding: .month, value: -3, to: now) ?? now, calendar)
        case .custom(let from, let to):
            let first = min(from, to)
            let last = max(from, to)
            return "date:" + Self.day(first, calendar) + ".." + Self.day(last, calendar)
        }
    }

    var maxEntries: Int {
        window == .recent ? Self.recentEntries : Int.max
    }

    var maxBytes: Int {
        window == .recent ? Self.recentBytes : limitMB * 1024 * 1024
    }

    private func since(_ date: Date, _ calendar: Calendar) -> String {
        "date:" + Self.day(date, calendar) + ".."
    }

    static func day(_ date: Date, _ calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    // MARK: Persistence per server origin

    private static func key(_ origin: URL) -> String {
        "offline-policy." + SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(origin: URL) -> OfflinePolicy {
        guard let data = UserDefaults.standard.data(forKey: key(origin)),
              let policy = try? JSONDecoder().decode(OfflinePolicy.self, from: data) else { return OfflinePolicy() }
        return policy
    }

    func save(origin: URL) {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.key(origin))
        }
    }
}

/// Keeps the chosen period of mail on this iPhone: downloads new and changed
/// conversations (and attachments up to 10 MB when chosen), and deletes those that left
/// the period. Runs when the app becomes active, when the server announces new mail, when
/// a usable network appears and when the settings change.
@MainActor
final class OfflineSync: ObservableObject {
    static let shared = OfflineSync()

    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var lastSynced: Date?
    /// Attachments wait for Wi-Fi: the network is metered and the policy keeps them for Wi-Fi.
    @Published private(set) var waitingForWiFi = false

    private var server: MailServer?
    private var pageSize = 50
    private var onSessionExpired: ((MailError) -> Void)?
    private var task: Task<Void, Never>?
    private var again = false
    private var againManual = false
    private let monitor = NWPathMonitor()
    private var online = true
    private var metered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor in self?.networkChanged(online: online, metered: metered) }
        }
        monitor.start(queue: DispatchQueue(label: "offline-sync.network"))
    }

    /// Binds the sync to the signed-in server; nil stops it.
    func configure(server: MailServer?, pageSize: Int, onSessionExpired: ((MailError) -> Void)?) {
        if server?.token != self.server?.token { stop() }
        self.server = server
        self.pageSize = max(1, pageSize)
        self.onSessionExpired = onSessionExpired
    }

    func stop() {
        again = false
        task?.cancel()
    }

    /// Starts a sync. `manual` (the Sync now button) checks every conversation even when
    /// the server revision did not change. Mail syncs on any network; attachments follow
    /// the Wi-Fi-only setting.
    func start(manual: Bool = false) {
        guard let server else { return }
        if running {
            again = true
            againManual = againManual || manual
            return
        }
        if !manual && !online { return }
        let policy = OfflinePolicy.load(origin: server.origin)
        let attachments = Self.downloadsAttachments(policy, metered: metered)
        waitingForWiFi = policy.includeAttachments && !attachments && policy.window != .recent
        running = true
        done = 0
        total = 0
        error = nil
        message = nil
        let size = pageSize
        task = Task { [weak self] in
            // Changes made offline go first, so the downloaded copies include them.
            await OfflineJournal.shared.replay(server: server, onSessionExpired: self?.onSessionExpired)
            let listed = Date()
            do {
                let stopped = try await Self.run(
                    server: server, policy: policy, attachments: attachments, pageSize: size, force: manual
                ) { done, total in
                    self?.done = done
                    self?.total = total
                }
                self?.message = stopped ? "Storage limit reached: the newest mail that fits is kept." : nil
                self?.lastSynced = Date()
                OfflineJournal.shared.noteContact(listed)
            } catch is CancellationError {
                // Stopped by sign-out or restarted with new settings.
            } catch {
                if let failure = error as? MailError, failure.expired { self?.onSessionExpired?(failure) }
                else if !OfflineMailbox.isUnreachable(error) { self?.error = error.localizedDescription }
            }
            try? await ConversationCache.shared.flush(session: server.token)
            self?.finished()
        }
    }

    /// Runs one sync and waits for it, for background refresh. iOS cancelling the refresh
    /// stops the sync; what was saved so far is kept.
    func runInBackground(server: MailServer) async {
        if self.server?.token != server.token {
            configure(server: server, pageSize: pageSize, onSessionExpired: nil)
        }
        start()
        var waited: Task<Void, Never>?
        while let current = task, current != waited {
            waited = current
            await withTaskCancellationHandler {
                await current.value
            } onCancel: {
                Task { @MainActor in OfflineSync.shared.stop() }
            }
        }
    }

    /// Restarts with the settings just saved.
    func restart() {
        if running {
            again = true
            task?.cancel()
        } else {
            start()
        }
    }

    private func finished() {
        running = false
        task = nil
        if again {
            again = false
            let manual = againManual
            againManual = false
            start(manual: manual)
        }
    }

    private func networkChanged(online: Bool, metered: Bool) {
        let becameUsable = online && (!self.online || (self.metered && !metered))
        self.online = online
        self.metered = metered
        if let policy = server.map({ OfflinePolicy.load(origin: $0.origin) }) {
            waitingForWiFi = policy.includeAttachments && policy.window != .recent
                && !Self.downloadsAttachments(policy, metered: metered)
        }
        // Back online, or Wi-Fi replaced cellular: mail and waiting attachments catch up.
        if becameUsable { start() }
    }

    /// Whether this sync downloads attachments: chosen, and allowed on this network.
    nonisolated static func downloadsAttachments(_ policy: OfflinePolicy, metered: Bool) -> Bool {
        policy.includeAttachments && !(policy.attachmentsWifiOnly && metered)
    }

    /// Stamps per thread from a message listing, in listing order (newest first). A stamp
    /// changes when a message of the thread is added, removed or relabelled.
    nonisolated static func stamps(_ rows: [MailboxRow]) -> [(threadID: String, stamp: String)] {
        var order: [String] = []
        var parts: [String: [String]] = [:]
        for row in rows {
            let thread = row.message.threadId
            if parts[thread] == nil { order.append(thread) }
            parts[thread, default: []].append(row.message.id + "\u{1F}" + row.message.tags.sorted().joined(separator: ","))
        }
        return order.map { thread in
            let text = parts[thread, default: []].sorted().joined(separator: "\u{1E}")
            let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
            return (thread, digest)
        }
    }

    /// Lists the period once per account, so account views can be filtered offline. An
    /// account whose listing changed midway is left out (its view stays undecided).
    nonisolated private static func rememberAccounts(
        scope: SearchScope, period: [MailboxRow], server: MailServer, pageSize: Int
    ) async throws {
        let cache = ConversationCache.shared
        let session = server.token
        let accounts = await cache.catalog(session: session)?.accounts ?? []
        var membership = AccountMembership(checked: Set(period.map(\.message.id)))
        for account in accounts {
            var scoped = scope
            scoped.account = account.name
            var pages = PagedResults(threaded: false)
            var consistent = pages.append(try await server.search(scoped, page: 0, size: pageSize))
            while consistent, pages.hasMore {
                try Task.checkCancellation()
                consistent = pages.append(try await server.search(scoped, page: pages.lastPage + 1, size: pageSize))
            }
            if consistent { membership.members[account.name] = Set(pages.rows.map(\.message.id)) }
        }
        try await cache.storeMembership(membership, session: session)
    }

    /// Returns true when it stopped because the storage limit was reached.
    nonisolated private static func run(
        server: MailServer, policy: OfflinePolicy, attachments: Bool, pageSize: Int, force: Bool,
        progress: @escaping @MainActor (Int, Int) -> Void
    ) async throws -> Bool {
        let cache = ConversationCache.shared
        let session = server.token
        guard let query = policy.query(now: Date()) else {
            try await cache.unpinAll(session: session)
            return false
        }
        var manifest = await cache.manifest(session: session)
        var scope = SearchScope()
        scope.query = query
        scope.threaded = false

        // 1. List every message of the period, page by page.
        let first = try await server.search(scope, page: 0, size: pageSize)
        if !force, first.revision == manifest.revision, manifest.query == query,
           manifest.attachments == attachments {
            // Nothing changed, and attachments that waited for Wi-Fi are not due yet.
            return false
        }
        var pages = PagedResults(threaded: false)
        var consistent = pages.append(first)
        var snapshot = first
        while pages.hasMore {
            try Task.checkCancellation()
            snapshot = try await server.search(scope, page: pages.lastPage + 1, size: pageSize)
            if !pages.append(snapshot) {
                // Mail changed while listing: keep what is saved and finish on the next sync.
                consistent = false
                break
            }
        }
        let threads = stamps(pages.rows)
        await progress(0, threads.count)
        if consistent {
            try await rememberAccounts(scope: scope, period: pages.rows, server: server, pageSize: pageSize)
        }

        // 2. Delete what left the period (only from a complete listing).
        if consistent {
            let listed = Set(threads.map(\.threadID))
            let gone = manifest.entries.keys.filter { !listed.contains($0) }
            try await cache.remove(threadIDs: Array(gone), session: session)
        }
        if !policy.includeAttachments { try await cache.removePinnedAttachments(session: session) }
        manifest = await cache.manifest(session: session)

        // 3. Download new and changed conversations, newest first, within the storage limit.
        var used = 0
        for (position, thread) in threads.enumerated() {
            try Task.checkCancellation()
            let known = manifest.entries[thread.threadID]
            let present = await cache.hasConversation(threadID: thread.threadID, session: session)
            var conversation: MailConversation?
            if let known, known.stamp == thread.stamp, present {
                guard used + known.bytes <= policy.maxBytes else {
                    try await dropRemaining(threads, from: position, session: session)
                    return true
                }
                used += known.bytes
            } else {
                let (opened, data, _) = try await server.conversation(id: thread.threadID)
                guard used + data.count <= policy.maxBytes else {
                    try await dropRemaining(threads, from: position, session: session)
                    return true
                }
                try await cache.pin(data, threadID: thread.threadID, stamp: thread.stamp, session: session)
                used += data.count
                conversation = opened
            }
            if attachments {
                if conversation == nil { conversation = try await cache.read(threadID: thread.threadID, session: session) }
                for mail in conversation?.messages ?? [] {
                    for attachment in mail.details.attachments where attachment.size <= ConversationCache.maxAttachmentBytes {
                        if await cache.hasAttachment(threadID: thread.threadID, messageID: mail.id, index: attachment.index, session: session) {
                            used += attachment.size
                            continue
                        }
                        guard used + attachment.size <= policy.maxBytes else {
                            try await dropRemaining(threads, from: position + 1, session: session)
                            return true
                        }
                        try Task.checkCancellation()
                        let (data, _) = try await server.request(["messages", mail.id, "attachments", String(attachment.index)])
                        try await cache.storeAttachment(data, threadID: thread.threadID, messageID: mail.id, index: attachment.index, session: session)
                        used += data.count
                    }
                }
            }
            await progress(position + 1, threads.count)
            if position % 25 == 24 { try await cache.flush(session: session) }
        }
        await cache.setSyncState(
            revision: consistent ? snapshot.revision : nil, query: query,
            attachments: attachments, session: session
        )
        return false
    }

    /// Frees the older pinned conversations that no longer fit the storage limit.
    nonisolated private static func dropRemaining(_ threads: [(threadID: String, stamp: String)], from index: Int, session: String) async throws {
        let cache = ConversationCache.shared
        let pinned = await cache.manifest(session: session).entries
        let older = threads.dropFirst(index).map(\.threadID).filter { pinned[$0] != nil }
        try await cache.remove(threadIDs: older, session: session)
        // Not up to date: the next sync checks again.
        await cache.setSyncState(revision: nil, query: nil, attachments: false, session: session)
    }
}
