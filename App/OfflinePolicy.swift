import CryptoKit
import Foundation

/// What mail the iPhone keeps for offline reading. Stored per server origin.
struct OfflinePolicy: Codable, Equatable {
    enum Window: Codable, Equatable {
        case recent
        case week
        case month
        case threeMonths
        case custom(from: Date, to: Date)
    }

    static let recentEntries = 50
    static let recentBytes = 25 * 1024 * 1024
    static let limitChoices = [250, 500, 1000, 2000]

    var window: Window = .recent
    var includeAttachments = false
    var limitMB = 500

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

/// Downloads the conversations matching the policy into `ConversationCache`.
@MainActor
final class OfflineDownloader: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var done = 0
    @Published private(set) var total = 0
    @Published private(set) var error: String?
    @Published private(set) var message: String?

    private var task: Task<Void, Never>?

    func start(server: MailServer, policy: OfflinePolicy, pageSize: Int, onSessionExpired: @escaping (MailError) -> Void) {
        guard !running else { return }
        guard let query = policy.query(now: Date()) else {
            error = "Choose a time window to download mail."
            return
        }
        running = true
        done = 0
        total = 0
        error = nil
        message = nil
        task = Task { [weak self] in
            do {
                let stopped = try await Self.run(server: server, policy: policy, query: query, pageSize: pageSize) { done, total in
                    self?.done = done
                    self?.total = total
                }
                self?.message = stopped ? "Storage limit reached." : nil
            } catch is CancellationError {
                self?.message = "Cancelled."
            } catch {
                if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
                self?.error = error.localizedDescription
            }
            self?.running = false
        }
    }

    func cancel() {
        task?.cancel()
    }

    /// Returns true when it stopped because the byte limit was reached.
    private static func run(
        server: MailServer, policy: OfflinePolicy, query: String, pageSize: Int,
        progress: @escaping @MainActor (Int, Int) -> Void
    ) async throws -> Bool {
        let cache = ConversationCache.shared
        try await cache.setLimits(entries: policy.maxEntries, bytes: policy.maxBytes, session: server.token)
        var scope = SearchScope()
        scope.query = query
        scope.threaded = true
        var index = 0
        var done = 0
        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            let snapshot = try await server.search(scope, page: index, size: pageSize)
            let page = snapshot.page
            let rows = PagedResults.project(page, threaded: true).filter { !seen.contains($0.id) }
            let total = page.total
            await progress(done, total)
            for row in rows {
                try Task.checkCancellation()
                seen.insert(row.id)
                let (opened, data, _) = try await server.conversation(id: row.message.threadId)
                let used = try await cache.usage(session: server.token).bytes
                if used + data.count > policy.maxBytes { return true }
                try await cache.store(data, threadID: opened.id, session: server.token)
                done += 1
                await progress(done, total)
            }
            index += 1
            if index * page.size >= page.total || page.slots.isEmpty { return false }
        }
    }
}
