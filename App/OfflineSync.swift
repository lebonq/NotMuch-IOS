import Foundation
import Network
import SwiftUI

@MainActor
final class OfflineSync: ObservableObject {
    static let shared = OfflineSync()

    @Published private(set) var status = MailIndexStatus()
    @Published private(set) var running = false
    @Published private(set) var error: String?
    @Published private(set) var supported: Bool?
    @Published private(set) var refreshed = 0

    private var server: MailServer?
    private var onSessionExpired: ((MailError) -> Void)?
    private var task: Task<Void, Never>?
    private var generation = 0
    private var again = false
    private let monitor = NWPathMonitor()
    private var online = true
    private var metered = false
    private var forceContent = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let metered = path.isExpensive || path.isConstrained
            Task { @MainActor in
                guard let self else { return }
                // Back online, or Wi-Fi replaced cellular: mail and waiting attachments catch up.
                let reconnected = online && (!self.online || (self.metered && !metered))
                self.online = online
                self.metered = metered
                OfflineContent.shared.networkChanged(server: self.server, metered: metered)
                if reconnected { self.start() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "offline-mail.network"))
    }

    func configure(server: MailServer?, onSessionExpired: ((MailError) -> Void)?) {
        if server?.token != self.server?.token || server?.origin != self.server?.origin {
            stop()
            supported = nil
            error = nil
            status = MailIndexStatus()
        }
        if let server { OfflineJournal.shared.bind(origin: server.origin) }
        self.server = server
        self.onSessionExpired = onSessionExpired
    }

    func stop() {
        generation += 1
        again = false
        task?.cancel()
        task = nil
        running = false
    }

    func stopAndWait() async {
        let previous = task
        stop()
        await previous?.value
    }

    func setMode(_ mode: MailIndexMode) async {
        guard let server else { return }
        stop()
        let current = generation
        do {
            let newStatus = try await MailIndex.shared.setMode(mode, server: server)
            guard current == generation else { return }
            status = newStatus
            error = nil
            refreshed += 1
            if mode == .enabled { start() }
        } catch {
            if current == generation { self.error = error.localizedDescription }
        }
    }

    /// Restarts with the content settings just saved. `force` (Sync now) re-checks every
    /// conversation of the period even when the server revision did not change.
    func restartContent(force: Bool = false) {
        stop()
        forceContent = force
        start()
    }

    func start() {
        guard let server else { return }
        guard !running else {
            again = true
            return
        }
        running = true
        error = nil
        let current = generation
        let force = forceContent
        forceContent = false
        task = Task {
            defer {
                if generation == current {
                    running = false
                    task = nil
                    if again {
                        again = false
                        start()
                    }
                }
            }
            do {
                let saved = try await MailIndex.shared.status(server)
                guard generation == current else { return }
                status = saved
                guard online else { return }
                let (data, response) = try await server.request(["capabilities"])
                let caps = try MailServer.decode(MailCapabilities.self, from: data)
                try Task.checkCancellation()
                supported = caps.features.contains("mail_index")
                OfflineJournal.shared.setFeatures(caps.features)
                if let stamp = response.value(forHTTPHeaderField: "X-Db-Revision"),
                   let store = stamp.split(separator: ":").first {
                    try await ConversationCache.shared.observe(revision: stamp, session: server.token)
                    try Task.checkCancellation()
                    OfflineJournal.shared.noteStore(String(store))
                }
                // Record (or check) the login even when nothing waits, so edits made offline
                // later are tied to it.
                _ = try? await OfflineJournal.shared.verifyIdentity(server: server)
                await OfflineJournal.shared.replay(server: server, onSessionExpired: onSessionExpired)
                try Task.checkCancellation()
                if supported == true {
                    let initial = try await MailIndex.shared.checkpoint(server)
                    if initial.mode == .enabled {
                        try await download(server, generation: current)
                    }
                }
                guard generation == current else { return }
                if supported == true, status.mode == .enabled {
                    if let synced = status.synced { OfflineJournal.shared.noteContact(synced) }
                    refreshed += 1
                }
            } catch is CancellationError {
                return
            } catch {
                guard generation == current else { return }
                if let failure = error as? MailError, failure.expired { onSessionExpired?(failure) }
                else if !OfflineMailbox.isUnreachable(error) { self.error = error.localizedDescription }
            }
            // The chosen period's full conversations, after the list (and its failures) are settled.
            guard generation == current, !Task.isCancelled else { return }
            await OfflineContent.shared.sync(
                server: server, metered: metered, force: force, onSessionExpired: onSessionExpired
            )
        }
    }

    private func download(_ server: MailServer, generation current: Int) async throws {
        var resets = 0
        while !Task.isCancelled, generation == current {
            let checkpoint = try await MailIndex.shared.checkpoint(server)
            guard checkpoint.mode == .enabled else { return }
            let response: Data
            if let cursor = checkpoint.live {
                (response, _) = try await server.request(["mail-index", "changes"], query: [.init(name: "cursor", value: cursor)])
            } else {
                let query = [URLQueryItem(name: "cursor", value: checkpoint.staging), URLQueryItem(name: "after", value: checkpoint.next)]
                    .filter { $0.value != nil }
                (response, _) = try await server.request(["mail-index", "snapshot"], query: query)
            }
            try Task.checkCancellation()
            let reply = try MailServer.decode(MailIndexReply.self, from: response)
            if reply.status == .reset {
                resets += 1
                if resets > 2 { throw MailError("The offline list changed while downloading. Retry the download.") }
            }
            OfflineJournal.shared.noteStore(reply.store)
            let more = try await MailIndex.shared.apply(reply, server: server, expected: checkpoint)
            let saved = try await MailIndex.shared.status(server)
            guard generation == current else { return }
            status = saved
            if !more { return }
        }
    }

    func runInBackground(server: MailServer) async {
        if self.server?.token != server.token || self.server?.origin != server.origin {
            configure(server: server, onSessionExpired: nil)
        }
        if task == nil { start() }
        guard let task else { return }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor in OfflineSync.shared.stop() }
        }
    }
}
