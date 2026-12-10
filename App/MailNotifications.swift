import BackgroundTasks
import Foundation
import UserNotifications

/// One page of `GET /notifications/arrivals`: what the server announced after a cursor.
struct ArrivalPage: Decodable, Equatable {
    struct Arrival: Decodable, Equatable {
        let seq: Int
        let messageId: String?
        let threadId: String?
        let sender: String
        let subject: String
        let date: Int
        let more: Int
    }

    let cursor: String
    let gap: Bool
    let omitted: Int
    let arrivals: [Arrival]
    let available: Bool
    let error: String?
    let enabled: Bool
    let quiet: Bool
    let hideContent: Bool
}

/// A local notification to post, built from the server's arrival journal.
struct MailAlert: Equatable {
    let identifier: String
    let title: String
    let body: String
    let threadId: String?
    let messageId: String?
}

/// Pure mapping from arrival pages to notifications, one per new message.
enum NotificationContract {
    /// Device-local switches; the policy (scope, muted accounts, quiet hours,
    /// content privacy) is the server's, shared with the desktop and the PWA.
    static let enabledKey = "mail-notifications"
    static let soundKey = "mail-notification-sound"
    static let cursorKey = "mail-arrival-cursor"
    static let originKey = "mail-arrival-origin"
    static let lastCheckKey = "mail-arrival-last-check"
    static let errorKey = "mail-arrival-error"
    static let refreshTask = "org.notmuchrust.ios.mail-check"
    /// A burst larger than this is shown as the newest messages plus one summary.
    static let maxAlerts = 8

    static func alerts(for page: ArrivalPage) -> [MailAlert] {
        // Disabled or quiet hours: stay silent. The caller still advances the cursor so this
        // mail is not announced later.
        guard page.enabled, !page.quiet else { return [] }
        var alerts: [MailAlert] = []
        var summarized = page.omitted
        for arrival in page.arrivals {
            summarized += arrival.more
            guard let id = arrival.messageId else { continue }
            let sender = arrival.sender.trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = arrival.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            // Hidden content, or an arrival the server could not describe.
            let hidden = page.hideContent || (sender.isEmpty && subject.isEmpty)
            alerts.append(MailAlert(
                identifier: "mail-\(id)",
                title: hidden ? "New mail" : (sender.isEmpty ? "Unknown sender" : sender),
                body: hidden ? "One new message" : (subject.isEmpty ? "(no subject)" : subject),
                threadId: arrival.threadId,
                messageId: id
            ))
        }
        if alerts.count > maxAlerts {
            summarized += alerts.count - maxAlerts
            alerts.removeFirst(alerts.count - maxAlerts)
        }
        if summarized > 0 {
            alerts.insert(MailAlert(
                identifier: "mail-summary-\(page.cursor)",
                title: "New mail",
                body: summarized == 1 ? "One more new message" : "\(summarized) more new messages",
                threadId: nil, messageId: nil
            ), at: 0)
        }
        if page.gap {
            alerts.insert(MailAlert(
                identifier: "mail-gap-\(page.cursor)",
                title: "New mail",
                body: page.hideContent
                    ? "Some new mail may not have been announced"
                    : "Some new mail may not have been announced. Open the app to check your inbox.",
                threadId: nil, messageId: nil
            ), at: 0)
        }
        return alerts
    }

    /// The query for the next poll; `nil` asks for a silent baseline.
    static func query(cursor: String?) -> [URLQueryItem] {
        cursor.map { [URLQueryItem(name: "after", value: $0)] } ?? []
    }
}

/// Serializes checks so the background task, the live stream and the settings
/// screen never post the same arrival twice.
actor MailNotifier {
    static let shared = MailNotifier()

    private let defaults: UserDefaults
    private var running: Task<Int, Error>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    nonisolated var isEnabled: Bool { UserDefaults.standard.bool(forKey: NotificationContract.enabledKey) }

    /// Fetches arrivals after the saved cursor and posts one notification each.
    /// The first check for a server only records a baseline, so old mail stays silent.
    @discardableResult
    func check(_ server: MailServer) async throws -> Int {
        guard defaults.bool(forKey: NotificationContract.enabledKey) else { return 0 }
        if let running { return try await running.value }
        let task = Task { try await poll(server) }
        running = task
        defer { running = nil }
        do {
            let posted = try await task.value
            defaults.removeObject(forKey: NotificationContract.errorKey)
            return posted
        } catch {
            defaults.set(error.localizedDescription, forKey: NotificationContract.errorKey)
            throw error
        }
    }

    /// Restarts from the server's current position without notifying.
    func baseline(_ server: MailServer) async throws -> ArrivalPage {
        let page = try await fetch(server, cursor: nil)
        save(page.cursor, for: server)
        return page
    }

    /// The server's detection state and policy, without moving this device's cursor.
    func serverStatus(_ server: MailServer) async throws -> ArrivalPage {
        try await fetch(server, cursor: nil)
    }

    func forget() {
        for key in [
            NotificationContract.cursorKey, NotificationContract.originKey,
            NotificationContract.lastCheckKey, NotificationContract.errorKey
        ] {
            defaults.removeObject(forKey: key)
        }
    }

    private func poll(_ server: MailServer) async throws -> Int {
        let origin = defaults.string(forKey: NotificationContract.originKey)
        let saved = origin == server.origin.absoluteString
            ? defaults.string(forKey: NotificationContract.cursorKey) : nil
        guard let saved else {
            _ = try await baseline(server)
            return 0
        }
        let page = try await fetch(server, cursor: saved)
        let alerts = NotificationContract.alerts(for: page)
        let sound = defaults.object(forKey: NotificationContract.soundKey) as? Bool ?? true
        for alert in alerts {
            try await post(alert, sound: sound)
        }
        // Advance only after every alert was handed to iOS: a failed post is retried next time.
        save(page.cursor, for: server)
        return alerts.count
    }

    private func fetch(_ server: MailServer, cursor: String?) async throws -> ArrivalPage {
        let (data, _) = try await server.request(
            ["notifications", "arrivals"], query: NotificationContract.query(cursor: cursor)
        )
        return try MailServer.decode(ArrivalPage.self, from: data)
    }

    private func save(_ cursor: String, for server: MailServer) {
        defaults.set(cursor, forKey: NotificationContract.cursorKey)
        defaults.set(server.origin.absoluteString, forKey: NotificationContract.originKey)
        defaults.set(Date(), forKey: NotificationContract.lastCheckKey)
    }

    private func post(_ alert: MailAlert, sound: Bool) async throws {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        content.body = alert.body
        if sound { content.sound = .default }
        if let thread = alert.threadId {
            content.threadIdentifier = thread
            content.userInfo["thread_id"] = thread
        }
        if let message = alert.messageId { content.userInfo["message_id"] = message }
        let request = UNNotificationRequest(identifier: alert.identifier, content: content, trigger: nil)
        try await UNUserNotificationCenter.current().add(request)
    }

    /// Posts a local notification now, to check permission and banner style.
    static func sendTest(sound: Bool) async throws {
        let content = UNMutableNotificationContent()
        content.title = "NotMuch Mail"
        content.body = "Test notification"
        if sound { content.sound = .default }
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "mail-test", content: content, trigger: nil)
        )
    }
}

/// Background App Refresh: iOS decides when to run it, typically every 15 minutes
/// to a few hours depending on how often the app is used and on battery state.
enum MailBackgroundRefresh {
    static func schedule() {
        guard MailNotifier.shared.isEnabled else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: NotificationContract.refreshTask)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: NotificationContract.refreshTask)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch {
            // Unavailable in the simulator and when Background App Refresh is off;
            // the settings screen reports the latter.
        }
    }

    static func run() async {
        schedule()
        guard MailNotifier.shared.isEnabled, let server = try? SessionStore.load() else { return }
        _ = try? await MailNotifier.shared.check(server)
    }
}
