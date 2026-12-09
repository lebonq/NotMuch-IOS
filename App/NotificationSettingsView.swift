import SwiftUI
import UIKit
import UserNotifications

/// Server-wide notification policy, shared with the desktop and the PWA
/// (`GET/PUT /preferences`, `notifications` and `hide_notification_content`).
/// Local sample shown under "Content". Fake data only; nothing is sent or read from the mailbox.
enum NotificationSample {
    static func lines(hideContent: Bool) -> (title: String, body: String) {
        hideContent ? ("New mail", "One new message") : ("Studio North", "Project update")
    }
}

struct NotificationPreferences: Codable, Equatable {
    var enabled: Bool
    /// `all`, `inbox` or `folders`.
    var scope: String
    var folders: [String]
    var mutedAccounts: [String]
    var quietHours: Bool
    var quietStart: String
    var quietEnd: String

    /// Minutes after midnight for an `HH:MM` value.
    static func minutes(_ value: String) -> Int? {
        let parts = value.split(separator: ":")
        guard parts.count == 2, let hours = Int(parts[0]), let minutes = Int(parts[1]),
              (0..<24).contains(hours), (0..<60).contains(minutes) else { return nil }
        return hours * 60 + minutes
    }

    static func time(_ minutes: Int) -> String {
        let wrapped = ((minutes % 1440) + 1440) % 1440
        return String(format: "%02d:%02d", wrapped / 60, wrapped % 60)
    }
}

struct NotificationPreferenceDocument: Decodable {
    let notifications: NotificationPreferences?
    let hideNotificationContent: Bool?
}

private struct NotificationPatch: Encodable {
    let notifications: NotificationPreferences
    let hideNotificationContent: Bool
}

private struct ServerNotificationSettings: Equatable {
    var preferences: NotificationPreferences
    var hideContent: Bool
}

struct NotificationSettingsView: View {
    let server: MailServer
    let capabilities: MailCapabilities?
    let accounts: [AccountSummary]
    let onSessionExpired: (MailError) -> Void

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(NotificationContract.enabledKey) private var deviceEnabled = false
    @AppStorage(NotificationContract.soundKey) private var sound = true
    @State private var permission: UNAuthorizationStatus?
    @State private var refresh: UIBackgroundRefreshStatus?
    @State private var status: ArrivalPage?
    @State private var draft: ServerNotificationSettings?
    @State private var saved: ServerNotificationSettings?
    @State private var version: String?
    @State private var smartFolders: [Mailbox] = []
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(Color.nmError) }
            if let notice { Text(notice).foregroundStyle(Color.nmMuted) }
            if !supported {
                Section {
                    Text("This server cannot send notifications to the iPhone app yet. Update the server to a version with the arrival journal.")
                        .foregroundStyle(Color.nmMuted)
                }
                .listRowBackground(Color.nmPanel)
            }
            deviceSection
            if let draft = Binding($draft) {
                serverSection(draft)
            }
        }
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 38)
        .font(.system(size: 15))
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .refreshable { await load() }
        .task { await load() }
        .onChange(of: scenePhase) { _, phase in
            // Returning from iOS Settings may have changed permission or Background App Refresh.
            if phase == .active { Task { await readDeviceState() } }
        }
    }

    private var supported: Bool { capabilities?.features.contains("notification_arrivals") == true }
    private var isAdmin: Bool { capabilities?.permissions.contains("admin") == true }

    // MARK: This iPhone

    private var heading: String {
        if !deviceEnabled { return "Off on this iPhone" }
        if permission == .denied { return "Blocked in iOS Settings" }
        if status?.enabled == false { return "On for this iPhone, but off on your server" }
        return "On for this iPhone"
    }

    private var deviceSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: deviceEnabled && permission != .denied ? "bell" : "bell.slash")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.nmAccentSoft, in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(heading).font(.system(size: 15, weight: .semibold))
                    Text(deviceDetail).font(.caption).foregroundStyle(Color.nmMuted)
                }
                Spacer(minLength: 4)
                if !deviceEnabled && supported {
                    Button("Turn on") { Task { await setDevice(true) } }
                        .buttonStyle(.borderedProminent)
                        .frame(minHeight: 44)
                }
            }
            .frame(minHeight: 44)
            Toggle("New-mail notifications", isOn: Binding(
                get: { deviceEnabled },
                set: { on in Task { await setDevice(on) } }
            ))
            .tint(Color.accentColor)
            .disabled(!supported)
            if deviceEnabled {
                Toggle("Play a sound", isOn: $sound)
                if permission == .denied {
                    warning("Notifications are blocked for NotMuch Rust in iOS Settings.")
                    Button { openSettings() } label: { Text("Open iOS Settings").nmSecondaryButton() }
                        .buttonStyle(.borderless)
                }
                if let refresh, refresh != .available {
                    warning(refresh == .restricted
                        ? "Background App Refresh is restricted on this iPhone: new mail is announced only while the app is open."
                        : "Background App Refresh is off for this app: new mail is announced only while the app is open. Turn it on in Settings → General → Background App Refresh.")
                }
                if let failure = UserDefaults.standard.string(forKey: NotificationContract.errorKey) {
                    warning("Last check failed: \(failure)")
                }
                if let detection = status, !detection.available {
                    warning(detection.error ?? "The server cannot detect new mail right now. Check the server logs.")
                }
                HStack {
                    Button { Task { await checkNow() } } label: { Text("Check now").nmSecondaryButton() }
                    Button { Task { await sendTest() } } label: { Text("Send a test notification").nmSecondaryButton() }
                }
                .buttonStyle(.borderless)
            }
        } header: {
            SectionHeader("This iPhone")
        } footer: {
            Text("iOS decides when the app checks in the background, often every 15 minutes to a few hours. Open app: within seconds.")
                .font(.caption)
                .foregroundStyle(Color.nmMuted)
        }
        .listRowBackground(Color.nmPanel)
    }

    private var deviceDetail: String {
        guard deviceEnabled else { return "Turn on to be told about each new message." }
        if status?.quiet == true { return "Quiet hours: notifications are paused." }
        guard let last = UserDefaults.standard.object(forKey: NotificationContract.lastCheckKey) as? Date else {
            return "Not checked yet."
        }
        return "Last checked " + last.formatted(.relative(presentation: .named))
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(Color.nmWarn)
    }

    // MARK: Server policy

    @ViewBuilder
    private func serverSection(_ draft: Binding<ServerNotificationSettings>) -> some View {
        Section {
            Toggle("Announce new mail", isOn: draft.preferences.enabled)
                .tint(Color.accentColor)
            if !isAdmin {
                Label("Read-only: only a server administrator can change these settings.", systemImage: "lock")
                    .font(.caption).foregroundStyle(Color.nmMuted)
            }
        } header: {
            SectionHeader("Your server")
        } footer: {
            Text("Applies to the desktop, the PWA and this iPhone.")
                .font(.caption).foregroundStyle(Color.nmMuted)
        }
        .listRowBackground(Color.nmPanel)
        .disabled(!isAdmin)

        Section {
            Picker("Content", selection: draft.hideContent) {
                Text("Sender and subject").tag(false)
                Text("New mail only").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            sampleNotification(hideContent: draft.wrappedValue.hideContent)
        } header: {
            SectionHeader("Content")
        } footer: {
            Text("Sample only. It shows what a notification looks like with this choice.")
                .font(.caption).foregroundStyle(Color.nmMuted)
        }
        .listRowBackground(Color.nmPanel)
        .disabled(!isAdmin)

        Section(header: SectionHeader("Notify for")) {
            Picker("New mail in", selection: draft.preferences.scope) {
                Text("All mail").tag("all")
                Text("Inbox").tag("inbox")
                Text("Smart folders").tag("folders")
            }
            if draft.wrappedValue.preferences.scope == "folders" {
                if smartFolders.isEmpty {
                    Text("No smart folders. Create one in Settings → Smart folders.")
                        .font(.caption).foregroundStyle(Color.nmMuted)
                }
                ForEach(smartFolders) { folder in
                    Toggle(folder.name, isOn: membership(folder.name, in: draft.preferences.folders))
                }
            }
        }
        .listRowBackground(Color.nmPanel)
        .disabled(!isAdmin)

        Section(header: SectionHeader("Quiet hours")) {
            Toggle("Pause notifications", isOn: draft.preferences.quietHours)
            if draft.wrappedValue.preferences.quietHours {
                DatePicker("From", selection: clock(draft.preferences.quietStart), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: clock(draft.preferences.quietEnd), displayedComponents: .hourAndMinute)
                Text("Mail that arrives during quiet hours is not announced afterwards.")
                    .font(.caption).foregroundStyle(Color.nmMuted)
            }
        }
        .listRowBackground(Color.nmPanel)
        .disabled(!isAdmin)

        if !accounts.isEmpty {
            Section(header: SectionHeader("Accounts")) {
                ForEach(accounts) { account in
                    Toggle(account.name, isOn: Binding(
                        get: { !draft.wrappedValue.preferences.mutedAccounts.contains(account.name) },
                        set: { on in
                            draft.wrappedValue.preferences.mutedAccounts.removeAll { $0 == account.name }
                            if !on { draft.wrappedValue.preferences.mutedAccounts.append(account.name) }
                        }
                    ))
                }
            }
            .listRowBackground(Color.nmPanel)
            .disabled(!isAdmin)
        }

        if isAdmin {
            Section {
                Button { Task { await saveServer() } } label: { Text("Save notification settings").nmSecondaryButton() }
                    .buttonStyle(.borderless)
                    .disabled(self.draft == saved)
            }
            .listRowBackground(Color.nmPanel)
        }
    }

    private func sampleNotification(hideContent: Bool) -> some View {
        let lines = NotificationSample.lines(hideContent: hideContent)
        return HStack(spacing: 10) {
            Image(systemName: "envelope.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.nmBackground)
                .frame(width: 30, height: 30)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(lines.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color.nmText)
                Text(lines.body).font(.system(size: 13)).foregroundStyle(Color.nmMuted)
            }
            Spacer(minLength: 0)
            Text("now").font(.system(size: 11)).foregroundStyle(Color.nmFaint)
        }
        .padding(10)
        .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Sample notification: \(lines.title), \(lines.body)")
    }

    private func membership(_ name: String, in list: Binding<[String]>) -> Binding<Bool> {
        Binding(
            get: { list.wrappedValue.contains(name) },
            set: { on in
                list.wrappedValue.removeAll { $0 == name }
                if on { list.wrappedValue.append(name) }
            }
        )
    }

    /// Edits an `HH:MM` value with a time picker; the date part is ignored.
    private func clock(_ value: Binding<String>) -> Binding<Date> {
        Binding(
            get: {
                let minutes = NotificationPreferences.minutes(value.wrappedValue) ?? 0
                return Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(minutes * 60))
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                value.wrappedValue = NotificationPreferences.time((parts.hour ?? 0) * 60 + (parts.minute ?? 0))
            }
        )
    }

    // MARK: Actions

    @MainActor private func load() async {
        await perform {
            await readDeviceState()
            guard supported else { return }
            status = try await MailNotifier.shared.serverStatus(server)
            try await loadServer()
            if capabilities?.features.contains("smart_folders") == true {
                let saved: SmartFolders = try await server.get(["smart-folders"])
                smartFolders = saved.folders
            }
        }
    }

    @MainActor private func readDeviceState() async {
        permission = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        refresh = UIApplication.shared.backgroundRefreshStatus
    }

    @MainActor private func loadServer() async throws {
        let (data, response) = try await server.request(["preferences"])
        let document = try MailServer.decode(NotificationPreferenceDocument.self, from: data)
        guard let preferences = document.notifications else {
            throw MailError("This server does not expose notification preferences.")
        }
        version = response.value(forHTTPHeaderField: "ETag")
        let loaded = ServerNotificationSettings(
            preferences: preferences, hideContent: document.hideNotificationContent ?? false
        )
        draft = loaded
        saved = loaded
    }

    @MainActor private func saveServer() async {
        await perform {
            guard let draft, let version else { throw MailError("Refresh notification settings before editing.") }
            let body = try MailServer.json(NotificationPatch(
                notifications: draft.preferences, hideNotificationContent: draft.hideContent
            ))
            do {
                let (data, _) = try await server.request(
                    ["preferences"], method: "PUT", body: body,
                    headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
                )
                let result = try MailServer.decode(OperationStatus.self, from: data)
                guard result.state == "succeeded" else {
                    throw MailError(result.error ?? "Notification settings could not be saved.")
                }
            } catch let failure as MailError where failure.isConflict || failure.status == 412 {
                try await loadServer()
                throw MailError("Notification settings changed on another device. The current values are shown; apply your change again if still wanted.")
            }
            try await loadServer()
            status = try await MailNotifier.shared.serverStatus(server)
            notice = "Notification settings saved."
        }
    }

    @MainActor private func setDevice(_ on: Bool) async {
        await perform {
            guard on else {
                deviceEnabled = false
                await MailNotifier.shared.forget()
                MailBackgroundRefresh.schedule()
                notice = "Notifications are off on this iPhone."
                return
            }
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            await readDeviceState()
            guard granted else {
                throw MailError("Allow notifications for NotMuch Rust in iOS Settings, then turn this on again.")
            }
            // Start from the server's current position: existing mail stays silent.
            status = try await MailNotifier.shared.baseline(server)
            deviceEnabled = true
            MailBackgroundRefresh.schedule()
            notice = "Notifications are on for this iPhone."
        }
    }

    @MainActor private func checkNow() async {
        await perform {
            let posted = try await MailNotifier.shared.check(server)
            status = try await MailNotifier.shared.serverStatus(server)
            notice = posted == 0 ? "No new mail since the last check." : "Posted \(posted) notification\(posted == 1 ? "" : "s")."
        }
    }

    @MainActor private func sendTest() async {
        await perform {
            try await MailNotifier.sendTest(sound: sound)
            notice = "Test notification sent. Lock the iPhone or leave the app to see how it looks."
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        notice = nil
        defer { busy = false }
        do { try await action() } catch {
            if let failure = error as? MailError, failure.expired { onSessionExpired(failure) }
            else { self.error = error.localizedDescription }
        }
    }
}
