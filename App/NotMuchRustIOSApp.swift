import SwiftUI

@main
struct NotMuchRustIOSApp: App {
    @UIApplicationDelegateAdaptor(MailAppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("mail-appearance") private var theme = "system"
    @AppStorage(AccentChoice.storageKey) private var accent = AccentChoice.default.rawValue

    var body: some Scene {
        WindowGroup {
            InboxView()
                .tint(AccentChoice(stored: accent).color)
                .preferredColorScheme(theme == "light" ? .light : theme == "dark" ? .dark : nil)
                .onChange(of: accent, initial: true) { _, value in
                    // UIKit-hosted chrome (alerts, dialogs, tab bar, toggles) follows the window tint.
                    let color = UIColor(AccentChoice(stored: value).color)
                    for scene in UIApplication.shared.connectedScenes {
                        for window in (scene as? UIWindowScene)?.windows ?? [] { window.tintColor = color }
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                BackgroundRefresh.schedule()
                MailBackgroundRefresh.schedule()
            }
        }
        .backgroundTask(.appRefresh(BackgroundRefresh.identifier)) {
            await BackgroundRefresh.run()
        }
        .backgroundTask(.appRefresh(NotificationContract.refreshTask)) {
            await MailBackgroundRefresh.run()
        }
    }
}

private struct InboxView: View {
    @State private var address = ""
    @State private var server: MailServer?
    @State private var error: String?
    @State private var restored = false

    var body: some View {
        Group {
            if let server {
                MailboxView(server: server, onDisconnect: disconnect, onSessionExpired: expireSession)
                    .id(server.origin.absoluteString + "|" + server.token)
            } else {
                ConnectView(initialAddress: address, notice: error) { paired in
                    error = nil
                    server = paired
                }
            }
        }
        .task {
            guard !restored else { return }
            restored = true
            #if DEBUG
            if UIFixtureMode.isActive {
                server = UIFixtureMode.server
                return
            }
            #endif
            do {
                if let saved = try SessionStore.load() {
                    try? SessionStore.allowBackgroundAccess()
                    address = saved.origin.absoluteString
                    server = saved
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func disconnect() async throws {
        guard let server else { return }
        var notice: String?
        do { _ = try await server.request(["session"], method: "DELETE") }
        catch let failure as MailError where failure.expired {}
        catch { notice = "Server sign-out could not be confirmed. This iPhone was disconnected. \(error.localizedDescription)" }
        try SessionStore.clear()
        OfflineSync.shared.configure(server: nil, onSessionExpired: nil)
        await MailNotifier.shared.forget()
        self.server = nil
        self.error = notice
        do {
            _ = try await MailIndex.shared.setMode(.off, server: server)
            try await ConversationCache.shared.invalidate(session: server.token)
        }
        catch { self.error = [notice, "Offline copies could not be cleared."].compactMap { $0 }.joined(separator: " ") }
    }

    private func expireSession(_ failure: MailError) {
        guard let expiredServer = server else { return }
        let expiredSession = expiredServer.token
        OfflineSync.shared.configure(server: nil, onSessionExpired: nil)
        server = nil
        do {
            try SessionStore.clear()
            error = failure.localizedDescription
        } catch {
            self.error = "\(failure.localizedDescription) \(error.localizedDescription)"
        }
        Task {
            do {
                // The offline journal is not touched: waiting edits survive a sign-in.
                _ = try await MailIndex.shared.setMode(.off, server: expiredServer)
                try await ConversationCache.shared.invalidate(session: expiredSession)
            }
            catch { self.error = "\(failure.localizedDescription) Offline copies could not be cleared." }
        }
    }
}
