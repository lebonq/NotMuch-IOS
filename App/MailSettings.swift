import SwiftUI

struct ReaderPreferences: Codable, Equatable {
    /// Matches the server default (`prefer_text = false`): formatted until the server says otherwise.
    var preferText = false
    var foldQuotes = false
    var markRead = "never"
    var remoteImages = "blocked"
    /// Show the sender's address beside the name in the reader header.
    var senderAddress = false

    enum CodingKeys: String, CodingKey { case preferText, foldQuotes, markRead, remoteImages, senderAddress }

    /// Server `mark_read` values that mark an opened message read: on display or after two seconds.
    static let automaticReadPolicies: Set<String> = ["opened", "after_delay"]
}

extension ReaderPreferences {
    /// Tolerates documents from servers that predate a key.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        preferText = try values.decodeIfPresent(Bool.self, forKey: .preferText) ?? preferText
        foldQuotes = try values.decodeIfPresent(Bool.self, forKey: .foldQuotes) ?? foldQuotes
        markRead = try values.decodeIfPresent(String.self, forKey: .markRead) ?? markRead
        remoteImages = try values.decodeIfPresent(String.self, forKey: .remoteImages) ?? remoteImages
        senderAddress = try values.decodeIfPresent(Bool.self, forKey: .senderAddress) ?? senderAddress
    }
}

struct ComposeContent: Decodable {
    let signatures: [String: String]
    let templates: [String: String]
    let identityTemplates: [String: [String: String]]
    /// Optional: older servers omit them. Use `CompositionPreferences` for defaults.
    var autosaveSeconds: Int?
    var undoSendSeconds: Int?
    var replyBelow: Bool?
    var attachmentReminder: Bool?
    var warnEmptySubject: Bool?
    var plainText: Bool?
}

struct MailPreferences: Decodable {
    let reader: ReaderPreferences
    let composition: ComposeContent?
}

struct MailSettings: View {
    let server: MailServer
    let capabilities: MailCapabilities?
    let accounts: [AccountSummary]
    let onChange: () async -> Void
    let onSessionExpired: (MailError) -> Void

    @AppStorage("mail-appearance") private var theme = "system"
    @AppStorage(AccentChoice.storageKey) private var accent = AccentChoice.default.rawValue
    @AppStorage(ListStart.storageKey) private var listStart = "inbox"
    @State private var query = ""
    @State private var composition = CompositionPreferences()
    @State private var savedComposition = CompositionPreferences()
    @State private var compositionLoaded = false
    @State private var smartFolders: [SmartFolderEntry] = []
    @State private var rawPreferences: Data?
    @State private var backupURL: URL?
    @State private var confirmReset = false
    @State private var reader: ReaderPreferences?
    @State private var savedReader: ReaderPreferences?
    @State private var version: String?
    @State private var sync: SyncStatus?
    @State private var syncAccount: String?
    @State private var error: String?
    @State private var busy = false

    var body: some View {
        Form {
            Group {
            if let error { Text(error).foregroundStyle(Color.nmError) }
            if shows(.server) {
                Section {
                    serverCard
                    NavigationLink {
                        PairDeviceView(server: server, onSessionExpired: onSessionExpired)
                    } label: { settingsRow("Pair another device", "Show a code or QR to sign in elsewhere", "qrcode") }
                }
                .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.lookAndFeel) {
                Section(header: SectionHeader("Look and feel")) {
                    Picker("Theme", selection: $theme) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented)
                    .padding(2)
                    .background(Color.nmRaised, in: RoundedRectangle(cornerRadius: 9))
                    .listRowSeparatorTint(Color.nmDivider)
                    accentPicker
                    Picker("List starts as", selection: $listStart) {
                        Text("Inbox").tag(ListStart.inbox.stored)
                        Text("Last search").tag(ListStart.lastSearch.stored)
                        ForEach(startFolderChoices, id: \.self) { name in
                            Text(name).tag(ListStart.smartFolder(name).stored)
                        }
                    }
                }
                .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.composing), compositionLoaded {
                Section(header: SectionHeader("Composing")) {
                    Picker("Undo send", selection: $composition.undoSendSeconds) {
                        ForEach(undoChoices, id: \.self) { seconds in
                            Text(CompositionPreferences.undoSendChoices.first { $0.seconds == seconds }?.label
                                 ?? CompositionPreferences.intervalLabel(seconds)).tag(seconds)
                        }
                    }
                    Picker("Reply cursor goes", selection: $composition.replyBelow) {
                        Text("Above the quote").tag(false)
                        Text("Below the quote").tag(true)
                    }
                    Picker("Save drafts every", selection: $composition.autosaveSeconds) {
                        ForEach(autosaveChoices, id: \.self) { seconds in
                            Text(CompositionPreferences.intervalLabel(seconds)).tag(seconds)
                        }
                    }
                    Toggle("Attachment reminder", isOn: $composition.attachmentReminder)
                    Toggle("Warn on empty subject", isOn: $composition.warnEmptySubject)
                }
                .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
                .disabled(!isAdmin)
            }
            }
            Group {
            if shows(.reading), let reader = Binding($reader) {
                Section {
                    Picker("Message format", selection: reader.preferText) {
                        Text("Plain text").tag(true)
                        Text("Formatted").tag(false)
                    }
                    Toggle("Fold quoted text", isOn: reader.foldQuotes)
                    Toggle("Always show sender address", isOn: reader.senderAddress)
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
                } header: {
                    SectionHeader("Reading defaults")
                } footer: {
                    Text("Changes save automatically and apply on all your devices.")
                        .font(.system(size: 12)).foregroundStyle(Color.nmMuted)
                }
                .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
                .disabled(!isAdmin)
            }
            if shows(.sync), capabilities?.permissions.contains("sync") == true {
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
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.notifications) {
            Section(header: SectionHeader("Notifications")) {
                NavigationLink {
                    NotificationSettingsView(
                        server: server, capabilities: capabilities, accounts: accounts,
                        onSessionExpired: onSessionExpired
                    )
                } label: { settingsRow("Notifications", "New-mail alerts on this iPhone", "bell") }
            }
            .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.organisation) {
            Section(header: SectionHeader("Mail organisation")) {
                NavigationLink {
                    LabelManagementView(server: server, onChange: onChange, onSessionExpired: onSessionExpired)
                } label: { settingsRow("Labels", "Colours and names for tags", "tag") }
                NavigationLink {
                    SmartFolderEditorView(server: server, onChange: onChange, onSessionExpired: onSessionExpired)
                } label: { settingsRow("Smart folders", "Saved searches in the sidebar", "bookmark") }
                NavigationLink {
                    LabelRulesView(server: server, onSessionExpired: onSessionExpired)
                } label: { settingsRow("Label rules", "Tags added automatically (read-only)", "list.bullet.rectangle") }
                if capabilities?.features.contains("physical_operations") == true {
                    NavigationLink {
                        FileOperationReviewView(server: server, onSessionExpired: onSessionExpired)
                    } label: { settingsRow("Moves to review", "Pending file moves", "arrow.right.doc.on.clipboard") }
                }
            }
            .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.offline) {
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
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.contacts) {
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
                .listRowSeparatorTint(Color.nmDivider)
            }
            if shows(.backup) {
                Section(header: SectionHeader("Backup")) {
                    if let backupURL {
                        ShareLink(item: backupURL) {
                            settingsRow("Export settings", "Save a JSON copy of server and device settings", "square.and.arrow.up")
                        }
                    }
                    Button(role: .destructive) { confirmReset = true } label: {
                        settingsRow("Reset settings", "Composing, reading, theme, accent, list start", "arrow.counterclockwise")
                    }
                }
                .listRowBackground(Color.nmPanel)
                .listRowSeparatorTint(Color.nmDivider)
            }
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Find a setting")
        .confirmationDialog("Reset settings?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset settings", role: .destructive) { Task { await resetSettings() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(Self.resetSummary)
        }
        .onChange(of: theme) { _, _ in rebuildBackup() }
        .onChange(of: accent) { _, _ in rebuildBackup() }
        .onChange(of: listStart) { _, _ in rebuildBackup() }
        .onChange(of: composition) { _, _ in Task { await saveComposition() } }
        .task(id: reader) { await autosaveReader() }
        .nmScreenBackground()
        .nmClearsTabBar()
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

    static let resetSummary = "Resets the theme, accent colour and list start on this iPhone, and on the server the composing options (undo send, reply cursor, draft saving, reminders) and reading defaults (format, quotes, mark as read, remote images, links, sender address). Signatures, templates, label colours, trusted servers and accounts are not changed."

    private func shows(_ section: SettingsSection) -> Bool { section.matches(query) }

    private var undoChoices: [Int] {
        var values = CompositionPreferences.undoSendChoices.map(\.seconds)
        if !values.contains(composition.undoSendSeconds) { values.append(composition.undoSendSeconds); values.sort() }
        return values
    }

    private var autosaveChoices: [Int] {
        var values = CompositionPreferences.autosaveChoices
        if !values.contains(composition.autosaveSeconds) { values.append(composition.autosaveSeconds); values.sort() }
        return values
    }

    /// Smart folders, plus the current choice so a renamed or removed folder still shows.
    private var startFolderChoices: [String] {
        var names = smartFolders.map(\.name)
        if case .smartFolder(let current) = ListStart(stored: listStart), !names.contains(current) { names.append(current) }
        return names
    }

    private var accentPicker: some View {
        HStack {
            Text("Accent")
            Spacer()
            HStack(spacing: 10) {
                ForEach(AccentChoice.allCases) { choice in
                    Button { accent = choice.rawValue } label: {
                        Circle().fill(choice.color)
                            .frame(width: 26, height: 26)
                            .overlay(Circle().strokeBorder(Color.nmText, lineWidth: AccentChoice(stored: accent) == choice ? 2.5 : 0).padding(-3))
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(choice.title)
                    .accessibilityAddTraits(AccentChoice(stored: accent) == choice ? .isSelected : [])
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
                Text(hostName).font(.system(size: 15, weight: .semibold))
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
        SettingsRow(systemImage: symbol, title: title, detail: subtitle)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityHint(subtitle)
    }

    @MainActor private func load() async {
        await perform {
            try await loadReader()
            if let list: SmartFolderList = try? await server.get(["smart-folders"]) { smartFolders = list.folders }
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
        rawPreferences = data
        let loaded = CompositionPreferences(preferences.composition)
        savedComposition = loaded
        composition = loaded
        compositionLoaded = true
        rebuildBackup()
    }

    @MainActor private func putPreferences(_ patch: PreferencesPatch, fallback: String) async throws {
        guard let version else { throw MailError("Refresh settings before editing.") }
        let (data, _) = try await server.request(
            ["preferences"], method: "PUT", body: MailServer.json(patch),
            headers: ["If-Match": version, "Idempotency-Key": UUID().uuidString.lowercased()]
        )
        let result = try MailServer.decode(OperationStatus.self, from: data)
        guard result.state == "succeeded" else { throw MailError(result.error ?? fallback) }
    }

    @MainActor private func saveComposition() async {
        let patch = composition.patch(from: savedComposition)
        guard compositionLoaded, !patch.isEmpty, !busy else { return }
        await perform {
            do {
                try await putPreferences(PreferencesPatch(composition: patch), fallback: "Composing options could not be saved.")
                try await loadReader()
                await onChange()
            } catch {
                composition = savedComposition
                throw error
            }
        }
    }

    @MainActor private func resetSettings() async {
        theme = "system"
        accent = AccentChoice.default.rawValue
        listStart = ListStart.inbox.stored
        guard isAdmin else { return }
        await perform {
            try await putPreferences(
                PreferencesPatch(reader: .defaults, composition: .defaults),
                fallback: "Settings could not be reset on the server.")
            try await loadReader()
            await onChange()
        }
    }

    private func rebuildBackup() {
        let now = Date()
        var local: [String: Any] = [
            "mail-appearance": theme, AccentChoice.storageKey: accent, ListStart.storageKey: listStart,
        ]
        if let data = try? JSONEncoder().encode(OfflinePolicy.load(origin: server.origin)),
           let policy = try? JSONSerialization.jsonObject(with: data) {
            local["offline-policy"] = policy
        }
        guard let document = try? SettingsBackup.document(serverPreferences: rawPreferences, local: local, date: now) else { return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(SettingsBackup.fileName(date: now))
        do {
            try document.write(to: url, options: .atomic)
            backupURL = url
        } catch { backupURL = nil }
    }

    /// Saves reading defaults shortly after the last change. A failed save restores the saved
    /// values and shows the error at the top of the form.
    @MainActor private func autosaveReader() async {
        guard isAdmin, let reader, let savedReader,
              !ReaderAutosave.patch(saved: savedReader, current: reader).isEmpty else { return }
        try? await Task.sleep(for: ReaderAutosave.debounce)
        while busy && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
        if Task.isCancelled { return }
        await saveReader()
        if error != nil, let restored = self.savedReader { self.reader = restored }
    }

    @MainActor private func saveReader() async {
        await perform {
            guard let reader, let savedReader else { throw MailError("Refresh reading defaults before editing.") }
            let patch = PreferencesPatch(reader: ReaderPatch.diff(from: savedReader, to: reader))
            guard !patch.isEmpty else { return }
            try await putPreferences(patch, fallback: "Reading defaults could not be saved.")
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
