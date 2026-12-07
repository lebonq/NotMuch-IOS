import SwiftUI

struct ReaderPreferences: Codable, Equatable {
    /// Matches the server default (`prefer_text = false`): formatted until the server says otherwise.
    var preferText = false
    var foldQuotes = false
    var markRead = "never"
    var remoteImages = "blocked"

    /// Server `mark_read` values that mark an opened message read: on display or after two seconds.
    static let automaticReadPolicies: Set<String> = ["opened", "after_delay"]
}

struct ComposeContent: Decodable {
    let signatures: [String: String]
    let templates: [String: String]
    let identityTemplates: [String: [String: String]]
}

struct MailPreferences: Decodable {
    let reader: ReaderPreferences
    let composition: ComposeContent?
}

private struct SyncStatus: Decodable {
    struct Outcome: Decodable {
        let account: String
        let error: String?
    }
    let enabled: Bool
    let running: Bool
    let error: String?
    let outcomes: [Outcome]
    let configurationVersion: String?
}

private struct SyncRequest: Encodable {
    let account: String?
    let expectedConfigVersion: String?
}

struct MailSettings: View {
    let server: MailServer
    let capabilities: MailCapabilities?
    let accounts: [AccountSummary]
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @AppStorage("mail-appearance") private var theme = "system"
    @State private var reader: ReaderPreferences?
    @State private var savedReader: ReaderPreferences?
    @State private var version: String?
    @State private var sync: SyncStatus?
    @State private var syncAccount: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            if let error { Text(error).foregroundStyle(Color.nmError) }
            Section { serverCard }
                .listRowBackground(Color.nmPanel)
            Section(header: SectionHeader("Appearance")) {
                Picker("Theme", selection: $theme) {
                    Text("System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.segmented)
            }
            .listRowBackground(Color.nmPanel)
            if let reader = Binding($reader) {
                Section(header: SectionHeader("Reading defaults")) {
                    Picker("Message format", selection: reader.preferText) {
                        Text("Plain text").tag(true)
                        Text("Formatted").tag(false)
                    }
                    Toggle("Fold quoted text", isOn: reader.foldQuotes)
                    Picker("Mark as read", selection: reader.markRead) {
                        Text("When opened").tag("opened")
                        Text("After a delay").tag("after_delay")
                        Text("Manually").tag("never")
                    }
                    Picker("Remote images", selection: reader.remoteImages) {
                        Text("Blocked").tag("blocked")
                        Text("Contacts").tag("contacts")
                        Text("Automatic").tag("automatic")
                    }
                    if isAdmin {
                        Button { Task { await saveReader() } } label: { Text("Save reading defaults").nmSecondaryButton() }
                            .buttonStyle(.borderless)
                            .disabled(self.reader == savedReader)
                    }
                }
                .listRowBackground(Color.nmPanel)
                .disabled(!isAdmin)
            }
            if capabilities?.permissions.contains("sync") == true {
                Section(header: SectionHeader("Sync")) {
                    Picker("Account", selection: $syncAccount) {
                        Text("All accounts").tag(nil as String?)
                        ForEach(accounts) { account in
                            Text(account.name).tag(Optional(account.name))
                        }
                    }
                    if let sync {
                        if sync.running { ProgressView("Synchronizing") }
                        if let failure = sync.error { Text(failure).foregroundStyle(.red) }
                        ForEach(Array(sync.outcomes.enumerated()), id: \.offset) { _, outcome in
                            if let failure = outcome.error {
                                Text("\(outcome.account): \(failure)").foregroundStyle(.red)
                            }
                        }
                    }
                }
                .listRowBackground(Color.nmPanel)
            }
            Section(header: SectionHeader("Notifications")) {
                NavigationLink {
                    NotificationSettingsView(
                        server: server, capabilities: capabilities, accounts: accounts,
                        onSessionExpired: onSessionExpired
                    )
                } label: { settingsRow("Notifications", "New-mail alerts on this iPhone", "bell") }
            }
            .listRowBackground(Color.nmPanel)
            Section(header: SectionHeader("Mail organisation")) {
                NavigationLink {
                    LabelManagementView(server: server, onChange: onChange, onSessionExpired: onSessionExpired)
                } label: { settingsRow("Labels", "Colours and names for tags", "tag") }
                NavigationLink {
                    SmartFolderEditorView(server: server, onChange: onChange, onSessionExpired: onSessionExpired)
                } label: { settingsRow("Smart folders", "Saved searches in the sidebar", "bookmark") }
                if capabilities?.features.contains("physical_operations") == true {
                    NavigationLink {
                        FileOperationReviewView(server: server, onSessionExpired: onSessionExpired)
                    } label: { settingsRow("Moves to review", "Pending file moves", "arrow.right.doc.on.clipboard") }
                }
            }
            .listRowBackground(Color.nmPanel)
            Section {
                NavigationLink {
                    OfflineSettingsView(
                        server: server, tagColors: [:],
                        pageSize: min(50, capabilities?.limits.searchPageSize ?? 50),
                        onSessionExpired: onSessionExpired
                    )
                } label: { settingsRow("Offline mail", "Keep mail on this iPhone", "arrow.down.circle") }
            } header: {
                HStack(spacing: 8) {
                    Text("Offline mail")
                    Text("Work in progress")
                        .font(.caption2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.nmWarnSoft))
                        .foregroundStyle(Color.nmWarn)
                        .textCase(nil)
                }
            }
            .listRowBackground(Color.nmPanel)
            Section(header: SectionHeader("Contacts and accounts")) {
                if capabilities?.features.contains("contact_book") == true {
                    NavigationLink {
                        ContactsEditor(server: server, canEdit: isAdmin, onSessionExpired: onSessionExpired)
                    } label: { settingsRow("Contacts", "People and groups", "person.2") }
                }
                NavigationLink {
                    AccountsManager(
                        server: server, capabilities: capabilities,
                        onChange: onChange, onSessionExpired: onSessionExpired
                    )
                } label: { settingsRow("Accounts and sending identities", "Filters, sending and sync", "person.crop.circle") }
            }
            .listRowBackground(Color.nmPanel)
        }
        .nmScreenBackground()
        .listSectionSpacing(.compact)
        .environment(\.defaultMinListRowHeight, 38)
        .font(.system(size: 15))
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .refreshable { await load() }
        .task { await load() }
        .task(id: sync?.running) {
            guard sync?.running == true else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                    sync = try await server.get(["sync", "status"])
                    if sync?.running != true { return }
                } catch {
                    if !Task.isCancelled { present(error) }
                    return
                }
            }
        }
    }

    private var isAdmin: Bool { capabilities?.permissions.contains("admin") == true }

    private var hostName: String { server.origin.host ?? server.origin.absoluteString }

    private var syncSummary: String? {
        guard let sync else { return nil }
        if sync.running { return "Synchronizing" }
        if sync.error != nil { return "Sync error" }
        return sync.enabled ? "Sync idle" : "Sync off"
    }

    private var serverCard: some View {
        HStack(spacing: 12) {
            InitialsAvatar(name: hostName, size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(hostName).font(.system(size: 15, weight: .semibold, design: .monospaced))
                Text(isAdmin ? "Administrator" : "Signed in")
                    .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                if let syncSummary {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(sync?.error != nil ? Color.nmError : (sync?.running == true ? Color.nmWarn : Color.nmOK))
                            .frame(width: 7, height: 7)
                        Text(syncSummary).font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                    }
                }
            }
            Spacer()
            if capabilities?.permissions.contains("sync") == true {
                Button("Sync now") { Task { await startSync() } }
                    .font(.system(size: 12, weight: .medium))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(sync?.running == true)
            }
        }
        .padding(10)
    }

    private func settingsRow(_ title: String, _ subtitle: String, _ symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(Color.nmMuted)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(Color.nmMuted)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }

    @MainActor private func load() async {
        await perform {
            try await loadReader()
            if capabilities?.permissions.contains("sync") == true {
                sync = try await server.get(["sync", "status"])
            }
        }
    }

    @MainActor private func loadReader() async throws {
        let (data, response) = try await server.request(["preferences"])
        let preferences = try MailServer.decode(MailPreferences.self, from: data)
        version = response.value(forHTTPHeaderField: "ETag")
        reader = preferences.reader
        savedReader = preferences.reader
    }

    @MainActor private func saveReader() async {
        await perform {
            guard let reader, let version else { throw MailError("Refresh reading defaults before editing.") }
            let (data, _) = try await server.request(
                ["preferences"], method: "PUT", body: MailServer.json(["reader": reader]),
                headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
            )
            let result = try MailServer.decode(OperationStatus.self, from: data)
            guard result.state == "succeeded" else {
                throw MailError(result.error ?? "Reading defaults could not be saved.")
            }
            try await loadReader()
            await onChange()
        }
    }

    @MainActor private func startSync() async {
        await perform {
            let input = SyncRequest(account: syncAccount, expectedConfigVersion: sync?.configurationVersion)
            let (data, _) = try await server.request(
                ["sync"], method: "POST", body: MailServer.json(input),
                headers: ["Idempotency-Key": UUID().uuidString.lowercased()]
            )
            sync = try MailServer.decode(SyncStatus.self, from: data)
        }
    }

    @MainActor private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() } catch { present(error) }
    }

    @MainActor private func present(_ failure: Error) {
        if let failure = failure as? MailError, failure.expired { onSessionExpired(failure) }
        else { error = failure.localizedDescription }
    }
}

struct ContactBook: Codable, Equatable {
    struct Entry: Hashable {
        var name: String
        var email: String
        var additionalEmails: [String]?
        var phones: [String] = []
        var organization: [String] = []
    }

    var entries: [Entry]
    var groups: [String: [String]]
}
