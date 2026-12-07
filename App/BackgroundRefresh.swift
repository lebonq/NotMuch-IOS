import BackgroundTasks
import Foundation

/// While the app is closed, iOS wakes it now and then (when and how often is its choice:
/// usage, battery, network): changes made offline are sent and the offline period is
/// synced, so mail is current when the app opens without a connection.
enum BackgroundRefresh {
    static let identifier = "org.notmuchrust.ios.refresh"

    /// Asks iOS for the next wake-up, at the earliest in 30 minutes.
    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    @MainActor static func run() async {
        schedule()
        // Unreadable while the iPhone was never unlocked since starting: try next time.
        guard let server = try? SessionStore.load() else { return }
        OfflineJournal.shared.bind(origin: server.origin)
        await OfflineJournal.shared.replay(server: server, force: true)
        await OfflineSync.shared.runInBackground(server: server)
    }
}
