import SwiftUI
import UIKit
import UserNotifications

/// The conversation a tapped notification asks the mailbox to open.
@MainActor
final class NotificationRouter: ObservableObject {
    struct Target: Equatable {
        let threadId: String
        let messageId: String?

        /// A placeholder row: the reader loads the conversation by thread ID.
        var summary: MailSummary {
            MailSummary(
                id: messageId ?? "", threadId: threadId, subject: "", sender: "",
                senderName: "", date: nil, tags: [], snippet: nil
            )
        }
    }

    static let shared = NotificationRouter()
    @Published var target: Target?
}

final class MailAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Background checks run while the iPhone may be locked: keep the session readable after first unlock.
        try? SessionStore.allowBackgroundAccess()
        return true
    }

    /// Show new-mail banners while the app is open too, as the desktop does.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let thread = info["thread_id"] as? String, !thread.isEmpty else { return }
        let message = info["message_id"] as? String
        await MainActor.run {
            NotificationRouter.shared.target = .init(threadId: thread, messageId: message)
        }
    }
}
